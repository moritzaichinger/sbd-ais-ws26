# Exercise 9 — The dashboard, on demand

## 1. My design: a rollup table for both panels

Both panels read a **rollup table** `logs_rollup` (architecture C of the hints). The table `logs` keeps the raw
records for new questions.

| Panel | when a record arrives (write time) | when a screen refreshes (query time) |
|---|---|---|
| Error rate | compute `interval_start`, add 1 to the count of (interval, status) | sum the counts per interval and status |
| Crash report | check if the record is a severe crash, set `crash_user`, update the count and the inverted index on `crash_user` | use the index to find the crash rows, sum their counts, keep users with more than 2 |
| New questions | store the raw record in `logs` (inverted index on `severity`, `status`, `user_id`) | query `logs` |

`crash_user` is the user if the record mentions a crash with severity High or Critical, otherwise `''`. So the
expensive part of the crash report (the regex on `content`) runs once per record when it arrives, not at every refresh.
The two queries are in section 5 of the notebook.

**The example** (raw records, no index) was correct, fresh and answered the new questions, but not fast and didn't
scale: the crash report scanned 2,033,277 values to find 6,715 rows, the error rate read all 2,000,000 records.

**Rejected alternative:** I tried a text index on `content` for the crash report (query time, in `logs`). The crash
report took 36 ms on its own, but with 50 screens refreshing it reached 672 ms p95. That missed the 100 ms target,
so I used the rollup for both panels. (Without the inverted index on `crash_user`, the rollup version still had
112 ms p95; with it, 63 ms.)

**What it costs:**
- `logs`: all 2,480,000 raw records (153 MB of sealed segments) plus the inverted index.
- `logs_rollup`: 21,600 rows. The error-rate-only rollup had 300 rows. Adding the crash user brought it to 21,600,
  because different users need separate counts. Its rows are all still in consuming segments ("none sealed yet").
- Pinot reads the topic twice, once per table.
- **New panel, e.g. crashes of any severity:** the rule "High or Critical" is fixed in `crash_user` when the record
  arrives. I would need a new rollup column or table with the new rule, and Pinot would have to read the topic again
  (records already read keep the old value). Until then it can be asked as a new question on `logs`, but that scans
  all records (~2 s), too slow for 50 screens.

## 2. Inside Pinot

### How much less work (`ui-stats.png`)

<img src="ui-stats.png" width="800" alt="Pinot Query Console: statistics of my query">

The error rate gained the most. The same panel, each run once alone:

| Error rate | timeUsedMs | numDocsScanned | numEntriesScannedInFilter | numEntriesScannedPostFilter |
|---|---|---|---|---|
| example (`logs`) | 152 | 2,480,000 | 0 | 4,960,000 |
| mine (`logs_rollup`) | 3 | 21,600 | 0 | 64,800 |

115× fewer records read, about 50× faster.

### Which operator does it (`ui-plan.png`)

<img src="ui-plan.png" width="800" alt="Pinot Query Console: EXPLAIN PLAN of my query">

`FILTER_MATCH_ENTIRE_SEGMENT` reads all 21,600 rollup rows across the segments (5,307 in the one shown).
`GROUP_BY` sums their stored counts by interval and status. The raw query had to read 2,480,000 rows, about 115 times
as many.

### Where Pinot remembers how far it has read (`ui-segment.png`)

<img src="ui-segment.png" width="600" alt="Pinot UI: metadata of a sealed segment">

The sealed segment for partition 0 stores offsets 0 to 100,000 (`segment.realtime.startOffset` and `endOffset`). The
next segment starts at 100,000. Pinot uses no consumer group. This matches design B from Exercise 7 because the data
and the read position are stored together.

### Late records without a watermark

A late record still belongs to its original 10-second interval. The next refresh includes it, so an older dashboard
value can change. In Exercise 8, Spark could drop old state after the watermark. Here Pinot keeps the counts and sums
them again at each refresh.

## 3. Output of `check_all`

```
tables logs, logs_rollup created; Pinot reads the topic `logs` (2,360,000 records) into them
  ...   0 s  records read: logs: 21,343, logs_rollup: starting
  ...  16 s  records read: logs: starting, logs_rollup: 712,947
  ...  32 s  records read: logs: 800,000, logs_rollup: 1,386,185
  ...  47 s  records read: logs: 1,170,071, logs_rollup: 2,021,008
  ...  63 s  records read: logs: 1,600,000, logs_rollup: 2,360,000
  ... all of the topic read after 79 s
   83 s  writing 2,000 live records/s into `logs` for 60 s; from 5 s on, 50 screens refresh the dashboard every 5 s (10 refreshes/s, both panels)
  133 s  450 dashboard refreshes done; waiting for the last answers
  143 s  120,000 live records written (6,018 late); waiting until Pinot has read them

THE CHECK: Pinot read the topic (2,360,000 records before the check) into logs, logs_rollup in 79 s;
           then 120,000 live records in 60 s, 6,018 of them late (by up to 30 s),
           while 50 screens refreshed the dashboard every 5 s (10 refreshes/s, both panels).
THE TRUTH: counted over every live record written, late ones included, in 5 complete 10-second intervals:
           134 problems (crash report) and 15 rows (error rate).

FAST: each panel answers in at most 100 ms (p95), at 10 refreshes/s
  crash report: time per answer, 50 screens refreshing      p50 18 ms · p95 63 ms             MET
    time per answer alone (one query, nothing else running) 19 ms
  error rate: time per answer, 50 screens refreshing        p50 7 ms · p95 28 ms              MET
    time per answer alone (one query, nothing else running) 5 ms

SCALES: each panel touches at most 1,000,000 records per query (scanned to find the rows + read),
        so that it stays fast when the log grows
  crash report: records touched per query                   17,378                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           17,378
    values read to count them (aggregate)                   52,134
  error rate: records touched per query                     17,762                            MET
    values scanned to find the rows (filter)                0
    records read (the rows found)                           17,762
    values read to count them (aggregate)                   53,286

FRESH: a record counts on the dashboard at most 5 s after it was written (p95)
  delay until a live record counts (error rate)             p50 0.0 s · p95 0.0 s             MET

CORRECT: at least 99 % of the rows of each panel right, late records included
  crash report: rows right                                  134 of 134 (100.0 %)              MET
  error rate: rows right                                    15 of 15 (100.0 %)                MET

NEW QUESTIONS: answered from the table `logs` within 5 s, without changing any table
  what happened to one user? (their last 20 failures)       23 ms                             MET
  which IP addresses caused the most vulnerability alerts?  283 ms                            MET

COST: what the tables store
  logs: rows                                                2,480,000
  logs: size of its sealed segments                         153 MB
  logs_rollup: rows                                         21,600
  logs_rollup: size of its sealed segments                  none sealed yet

RESULT: fast · scales · fresh · correct · new questions answered
```
