#!/bin/bash
# Firecrawl Health Monitor for Zabbix
# Usage: firecrawl_monitor.sh <metric>
set -uo pipefail

CONTAINERS=("firecrawl-api-1" "firecrawl-redis-1" "firecrawl-rabbitmq-1" "firecrawl-playwright-service-1" "firecrawl-nuq-postgres-1")
RABBITMQ_QUEUES=("extract.jobs" "nuq.queue_scrape.prefetch" "extract.dlq" "nuq.queue_crawl_finished.prefetch")

sanitize_name() {
    echo "$1" | sed 's/\./_/g'
}

# Get container status (1=running, 0=not running)
container_status() {
    local container="$1"
    local status
    status=$(docker inspect --format='{{.State.Running}}' "$container" 2>/dev/null || echo "false")
    if [ "$status" = "true" ]; then
        echo 1
    else
        echo 0
    fi
}

# Get container restart count
container_restart_count() {
    local container="$1"
    local result
    result=$(docker inspect --format='{{.RestartCount}}' "$container" 2>/dev/null)
    if [ -n "$result" ]; then
        echo "$result"
    else
        echo "-1"
    fi
}

# Get container CPU usage (percentage as integer)
container_cpu() {
    local container="$1"
    local result
    result=$(docker stats --no-stream --format '{{.CPUPerc}}' "$container" 2>/dev/null | sed 's/%//' | cut -d'.' -f1)
    if [ -n "$result" ]; then
        echo "$result"
    else
        echo "-1"
    fi
}

# Get container memory usage percentage (integer)
container_mem_pct() {
    local container="$1"
    local result
    result=$(docker stats --no-stream --format '{{.MemPerc}}' "$container" 2>/dev/null | sed 's/%//' | cut -d'.' -f1)
    if [ -n "$result" ]; then
        echo "$result"
    else
        echo "-1"
    fi
}

# Get container memory usage in bytes
container_mem_bytes() {
    local container="$1"
    local mem_str
    mem_str=$(docker stats --no-stream --format '{{.MemUsage}}' "$container" 2>/dev/null | cut -d'/' -f1)
    if [ -z "$mem_str" ]; then
        echo "-1"
        return
    fi
    echo "$mem_str" | awk '{
        val = $1
        if (match(val, /^([0-9.]+)(GiB|MiB|KiB|Ki)$/, arr)) {
            num = arr[1]
            unit = arr[2]
            if (unit == "GiB") num = num * 1024 * 1024 * 1024
            else if (unit == "MiB") num = num * 1024 * 1024
            else if (unit == "KiB" || unit == "Ki") num = num * 1024
            printf "%.0f\n", num
        } else {
            print "-1"
        }
    }' 2>/dev/null || echo "-1"
}

# API HTTP status code
api_http_code() {
    curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 http://localhost:3002/ 2>/dev/null || echo "000"
}

# API response time in milliseconds
api_response_time() {
    local result
    result=$(curl -s -o /dev/null -w '%{time_total}' --connect-timeout 5 --max-time 10 http://localhost:3002/ 2>/dev/null)
    if [ -n "$result" ]; then
        echo "$result" | awk '{printf "%.0f", $1 * 1000}'
    else
        echo "-1"
    fi
}

# Extract worker health check
worker_health() {
    local result
    result=$(docker exec firecrawl-api-1 node -e "fetch('http://localhost:3004/health').then(r=>r.text()).then(t=>process.stdout.write(t)).catch(e=>process.stdout.write('error'))" 2>/dev/null || echo "error")
    if echo "$result" | grep -q '"ok":true'; then
        echo 1
    else
        echo 0
    fi
}

# RabbitMQ queue metrics — uses a single query and caches results
_RMQ_CACHE=""
_rmq_refresh() {
    if [ -z "$_RMQ_CACHE" ]; then
        _RMQ_CACHE=$(docker exec firecrawl-rabbitmq-1 rabbitmqctl list_queues name messages messages_ready messages_unacknowledged consumers 2>/dev/null || true)
    fi
}

rabbitmq_queue() {
    local metric_type="$1"
    local queue_name="$2"
    _rmq_refresh
    local col
    case "$metric_type" in
        messages)   col=2 ;;
        consumers)  col=5 ;;
        ready)      col=3 ;;
        unacked)    col=4 ;;
        *)          col=2 ;;
    esac
    echo "$_RMQ_CACHE" | awk -F'\t' -v queue="$queue_name" -v c="$col" '$1 == queue {print $c; found=1} END {if(!found) print 0}'
}

# RabbitMQ node uptime
rabbitmq_uptime() {
    local result
    result=$(docker exec firecrawl-rabbitmq-1 rabbitmqctl status 2>/dev/null | grep 'Uptime' | head -1 | awk '{print $NF}')
    if [ -n "$result" ]; then
        echo "$result"
    else
        echo "-1"
    fi
}

# Redis metrics via redis-cli
redis_info_metric() {
    local section="$1"
    local key="$2"
    local result
    result=$(docker exec firecrawl-redis-1 redis-cli INFO "$section" 2>/dev/null | grep "^${key}:" | cut -d':' -f2)
    if [ -n "$result" ]; then
        echo "$result"
    else
        echo "-1"
    fi
}

# PostgreSQL readiness
postgres_ready() {
    local result
    result=$(docker exec firecrawl-nuq-postgres-1 pg_isready 2>/dev/null)
    if echo "$result" | grep -q "accepting connections"; then
        echo 1
    else
        echo 0
    fi
}

# Test crawl API
api_test_crawl() {
    local api_key
    api_key=$(docker exec firecrawl-api-1 printenv TEST_API_KEY 2>/dev/null || echo "")
    local result
    result=$(curl -s --connect-timeout 10 --max-time 30 -X POST http://localhost:3002/v1/crawl \
        -H "Content-Type: application/json" \
        -H "Authorization: Bearer $api_key" \
        -d '{"url":"https://example.com","scrapeOptions":{"onlyMainContent":true}}' 2>/dev/null)
    if echo "$result" | grep -q '"success":true'; then
        echo 1
    else
        echo 0
    fi
}

# Main dispatch
case "$1" in
    container.status.*)
        container="${1#container.status.}"
        container_status "$container"
        ;;
    container.restart_count.*)
        container="${1#container.restart_count.}"
        container_restart_count "$container"
        ;;
    container.cpu.*)
        container="${1#container.cpu.}"
        container_cpu "$container"
        ;;
    container.mem_pct.*)
        container="${1#container.mem_pct.}"
        container_mem_pct "$container"
        ;;
    container.mem_bytes.*)
        container="${1#container.mem_bytes.}"
        container_mem_bytes "$container"
        ;;
    api.http_code)
        api_http_code
        ;;
    api.response_time)
        api_response_time
        ;;
    worker.health)
        worker_health
        ;;
    rabbitmq.queue_messages.*)
        queue="${1#rabbitmq.queue_messages.}"
        queue=$(echo "$queue" | sed 's/_/./g')
        rabbitmq_queue "messages" "$queue"
        ;;
    rabbitmq.queue_consumers.*)
        queue="${1#rabbitmq.queue_consumers.}"
        queue=$(echo "$queue" | sed 's/_/./g')
        rabbitmq_queue "consumers" "$queue"
        ;;
    rabbitmq.queue_ready.*)
        queue="${1#rabbitmq.queue_ready.}"
        queue=$(echo "$queue" | sed 's/_/./g')
        rabbitmq_queue "ready" "$queue"
        ;;
    rabbitmq.queue_unacked.*)
        queue="${1#rabbitmq.queue_unacked.}"
        queue=$(echo "$queue" | sed 's/_/./g')
        rabbitmq_queue "unacked" "$queue"
        ;;
    rabbitmq.uptime)
        rabbitmq_uptime
        ;;
    redis.used_memory_bytes)
        redis_info_metric "memory" "used_memory"
        ;;
    redis.connected_clients)
        redis_info_metric "clients" "connected_clients"
        ;;
    redis.total_commands)
        redis_info_metric "stats" "total_commands_processed"
        ;;
    redis.keyspace_hits)
        redis_info_metric "stats" "keyspace_hits"
        ;;
    redis.keyspace_misses)
        redis_info_metric "stats" "keyspace_misses"
        ;;
    redis.evicted_keys)
        redis_info_metric "stats" "evicted_keys"
        ;;
    postgres.ready)
        postgres_ready
        ;;
    api.test_crawl)
        api_test_crawl
        ;;
    *)
        echo "UNKNOWN METRIC: $1"
        exit 1
        ;;
esac
