# Exercise 8 — The crash report, live

## 1. Decision: B — alert early, correct later

I chose B. The query waits 30 s for late records (watermark 30 s, because records are at most 30 s late), but with output mode `update` it doesn't hold the alerts back. It writes an alert as soon as a user has 3 severe crashes in an interval, and a new version of that alert (same key: interval + user) whenever the count changes.

- The **pager** keeps the first message per key, so the engineer gets the alert early.
- The **operations view** keeps the latest message per key, so the report gets updated as late records arrive.

In my run both teams were served (p95 15.3 s, 100 % correct).

**Downsides:**
- Every reader of `crash_alerts` has to handle several messages per key (809 messages for 638 problems). Just counting the messages would count problems twice.
- The page can show a lower count than the final report (e.g. 3 in the page, 4 in the report). Both come from the same stream, but the first version is not always the final one.
- Spark keeps every interval in its state for 30 s instead of 5 s, so it needs more memory.

**Why not A:** with `append` every alert waits until the watermark closes its interval, so about 30 s after the interval ends. That is too slow for the engineer (20 s).

**Why not C:** it would serve both teams too, but I would need two pipelines (the stream and the batch job of Exercise 7), and the pages and the report could disagree. The example shows how a fast stream can miss problems or report lower counts.

## 2. My query in Spark

```python
def start_query():
    records = read_stream().withWatermark("event_time", "30 seconds")   # wait up to 30 s for late records
    return write_alerts(crash_report(records), mode="update")          # alert at once, new version when the count changes
```

Spark runs the query in **micro-batches**. Each one reads the new records from `logs`, updates the count per (interval, user) in the **state**, writes the changed rows with more than 2 crashes to `crash_alerts`, and then notes the batch as done in the **checkpoint**. The **watermark** is the latest event time seen minus 30 s. When it passes the end of an interval, Spark removes that interval from the state.

### The restart (`ui-runs.png`)

<img src="ui-runs.png" width="800" alt="Spark UI: the runs of crash_alerts">

My two runs (the top two rows) have the **same ID** but a **different Run ID**. The ID is stored in the checkpoint, so Spark continues the same query; the Run ID is new for every start. The first run is FAILED because of the simulated crash.

From the checkpoint the restart reused:
- **the offsets**, so it continued in `logs` where the first run stopped,
- **the state**, so the counts of the open intervals were kept (the state rows of the new run start at ~2,500, not at 0),
- **the watermark** (the gap is ~31 s from the first batch of the new run).

The crash happened after the batch was written to Kafka but before it was committed, so Spark ran that batch again and wrote the same messages a second time (the 4 repeats). The check found all 638 problems with the correct counts.

**Exercise 7:** the checkpoint behaves like **A (state file)**: writing the data and saving the progress are two separate steps, so a crash in between means the batch is written twice. Here that is fine, because the replayed batch writes the same messages with the same keys, and the readers keep one message per key, like C in Exercise 7 (remove duplicates when reading).

### The alert delay (`ui-delay.png`)

<img src="ui-delay.png" width="800" alt="Spark UI: batch duration and global watermark gap">

- Batches usually took around 0.5–1 s, and the watermark gap was about 31 s.
- With `update`, an alert is written in the next micro-batch after the 3rd crash arrives. It doesn't wait for the watermark. (In the example with `append`, the alert delay was the watermark gap, about 7 s.)
- The watermark only decides when an interval is removed from the state and its count is final.
- p50 is −0.9 s, so half of the alerts came before the interval was even over. If one of the crashes arrives late, the first alert comes later too. The measured p95 was 15.3 s, so the requirement (20 s) is met.

### What it keeps and what it loses (`ui-state.png`)

| My query (watermark 30 s, `update`) | Example (watermark 5 s, `append`) |
|---|---|
| <img src="ui-state.png" width="400" alt="Spark UI: state of my query"> | <img src="ui-state-example.png" width="400" alt="Spark UI: state of the example"> |

- My query keeps about 2,000–2,500 state rows. Every 10 s the oldest interval gets removed, which makes the saw-tooth. The example only kept 400–1,050 rows, so my query needs more memory.
- No late rows were dropped in this run, and all report rows were correct. The example dropped some late crashes in almost every micro-batch, which is why its report was wrong.

## 3. The pager

The pager turned **809 messages into 638 pages**. It ignored:
- **4 repeats** (same key, same count): the batch that was written again after the restart.
- **167 updates** (same key, new count): these come from `update` mode, when a user gets another crash in the same interval or a late crash arrives.

Without the `if`, every message would be a page: 809 pages for 638 problems, so the engineer would be paged again for problems he already knows about.

## 4. Output of `check_all`

```
    1 s  query started; writing 2,000 live records/s into `logs`
         watch it in the Spark UI (http://localhost:4040 -> Structured Streaming) and the topic crash_alerts in Kafka UI
   46 s  the query stopped right after writing alerts (simulated crash)
   48 s  query restarted from its checkpoint
  131 s  260,000 records written (13,015 late); waiting until the query has processed them

THE CHECK: 260,000 log records in 130 s, 13,015 of them late (by up to 30 s);
           your query was stopped once and restarted from its checkpoint.
THE TRUTH: 638 problems (a user with more than 2 severe crashes in one 10-second interval) in 8 intervals,
           counted over every record written, late ones included.

ON-CALL ENGINEER: a page at most 20 s after the interval ends, for 95 % of the problems
  delay of the page after the interval ends             p50 -0.9 s · p95 15.3 s       MET
    (negative: paged before the interval was over)
  problems paged                                        638 of 638 (100.0 %)
  messages in crash_alerts → pages                      809 → 638
    ignored: repeats (written again after the restart)  4
    ignored: updates (a new count, same problem)        167

OPERATIONS TEAM: a correct report, at least 99 % of the rows right, late records included
  rows correct (right problem, right count)             638 of 638 (100.0 %)          MET
    missing: a problem not in the report                0
    wrong count                                         0
    extra: in the report, but not a problem             0
  read from                                             ops_view(messages)

RESULT: on-call engineer served (p95 15.3 s, needs ≤ 20 s) · operations team served (100.0 % correct, needs ≥ 99 %)
```
