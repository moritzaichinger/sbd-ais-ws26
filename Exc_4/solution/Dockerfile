# Build the application
FROM golang:1.27 AS builder

WORKDIR /app
COPY . /app
RUN sh /app/scripts/build-application.sh

# Run the application
FROM alpine AS run

WORKDIR /app
COPY --from=builder /app/ordersystem /app/ordersystem

EXPOSE 3000
CMD ["/app/ordersystem"]
