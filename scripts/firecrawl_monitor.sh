#!/bin/bash
# Firecrawl Health Monitor for Zabbix
# Usage: firecrawl_monitor.sh <metric>
set -uo pipefail

COMPOSE_PROJECT="${FIRECRAWL_COMPOSE_PROJECT:-firecrawl}"
API_URL="${FIRECRAWL_API_URL:-http://localhost:3002}"

# Map the historical container names used by the template to Docker Compose service labels.
service_for_container() {
    case "$1" in
        firecrawl-api-1) echo "api" ;;
        firecrawl-redis-1) echo "redis" ;;
        firecrawl-rabbitmq-1) echo "rabbitmq" ;;
        firecrawl-playwright-service-1) echo "playwright-service" ;;
        firecrawl-nuq-postgres-1) echo "nuq-postgres" ;;
        *) echo "" ;;
    esac
}

# Resolve a logical/historical container name to the current Docker container ID/name.
# Compose can prefix recreated containers (e.g. <id>_firecrawl-rabbitmq-1), so exact names are brittle.
resolve_container() {
    local logical="$1"
    local service cid

    if docker inspect "$logical" >/dev/null 2>&1; then
        echo "$logical"
        return 0
    fi

    service=$(service_for_container "$logical")
    if [ -n "$service" ]; then
        cid=$(docker ps -q \
            --filter "label=com.docker.compose.project=${COMPOSE_PROJECT}" \
            --filter "label=com.docker.compose.service=${service}" \
            | head -1)
        if [ -n "$cid" ]; then
            echo "$cid"
            return 0
        fi
    fi

    # Last-resort compatibility with prefixed names.
    cid=$(docker ps -a --format '{{.Names}}' | grep -E "(^|_)${logical}$" | head -1 || true)
    if [ -n "$cid" ]; then
        echo "$cid"
        return 0
    fi

    return 1
}

# Get container status (1=running, 0=not running/missing)
container_status() {
    local container="$1" resolved status
    resolved=$(resolve_container "$container") || { echo 0; return; }
    status=$(docker inspect --format='{{.State.Running}}' "$resolved" 2>/dev/null || echo "false")
    [ "$status" = "true" ] && echo 1 || echo 0
}

# Get container restart count. Return 0 for missing containers to remain valid for Numeric (unsigned);
# use container.status[*] triggers to alert on missing/down containers.
container_restart_count() {
    local container="$1" resolved result
    resolved=$(resolve_container "$container") || { echo 0; return; }
    result=$(docker inspect --format='{{.RestartCount}}' "$resolved" 2>/dev/null || true)
    [ -n "$result" ] && echo "$result" || echo 0
}

# Get container CPU usage (percentage as integer)
container_cpu() {
    local container="$1" resolved result
    resolved=$(resolve_container "$container") || { echo -1; return; }
    result=$(docker stats --no-stream --format '{{.CPUPerc}}' "$resolved" 2>/dev/null | sed 's/%//' | cut -d'.' -f1)
    [ -n "$result" ] && echo "$result" || echo "-1"
}

# Get container memory usage percentage (integer)
container_mem_pct() {
    local container="$1" resolved result
    resolved=$(resolve_container "$container") || { echo -1; return; }
    result=$(docker stats --no-stream --format '{{.MemPerc}}' "$resolved" 2>/dev/null | sed 's/%//' | cut -d'.' -f1)
    [ -n "$result" ] && echo "$result" || echo "-1"
}

# Get container memory usage in bytes
container_mem_bytes() {
    local container="$1" resolved mem_str
    resolved=$(resolve_container "$container") || { echo -1; return; }
    mem_str=$(docker stats --no-stream --format '{{.MemUsage}}' "$resolved" 2>/dev/null | cut -d'/' -f1)
    if [ -z "$mem_str" ]; then
        echo "-1"
        return
    fi
    echo "$mem_str" | awk '{
        val = $1
        if (match(val, /^([0-9.]+)(GiB|MiB|KiB|Ki|B)$/, arr)) {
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

api_http_code() {
    curl -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "${API_URL}/" 2>/dev/null || echo "000"
}

api_response_time() {
    local result
    result=$(curl -s -o /dev/null -w '%{time_total}' --connect-timeout 5 --max-time 10 "${API_URL}/" 2>/dev/null)
    [ -n "$result" ] && echo "$result" | awk '{printf "%.0f", $1 * 1000}' || echo "-1"
}

worker_health() {
    local api result
    api=$(resolve_container firecrawl-api-1) || { echo 0; return; }
    result=$(docker exec "$api" node -e "fetch('http://localhost:3004/health').then(r=>r.text()).then(t=>process.stdout.write(t)).catch(e=>process.stdout.write('error'))" 2>/dev/null || echo "error")
    echo "$result" | grep -q '"ok":true' && echo 1 || echo 0
}

_RMQ_CACHE=""
_rmq_container() { resolve_container firecrawl-rabbitmq-1; }
_rmq_refresh() {
    local rmq
    if [ -z "$_RMQ_CACHE" ]; then
        rmq=$(_rmq_container) || { _RMQ_CACHE=""; return; }
        _RMQ_CACHE=$(docker exec "$rmq" rabbitmqctl list_queues name messages messages_ready messages_unacknowledged consumers 2>/dev/null || true)
    fi
}

rabbitmq_queue() {
    local metric_type="$1" queue_name="$2" col
    _rmq_refresh
    case "$metric_type" in
        messages)   col=2 ;;
        consumers)  col=5 ;;
        ready)      col=3 ;;
        unacked)    col=4 ;;
        *)          col=2 ;;
    esac
    echo "$_RMQ_CACHE" | awk -F'\t' -v queue="$queue_name" -v c="$col" '$1 == queue {print $c; found=1} END {if(!found) print 0}'
}

rabbitmq_uptime() {
    local rmq started started_epoch now_epoch
    rmq=$(_rmq_container) || { echo 0; return; }
    # Avoid rabbitmqctl status here: it can exceed the Zabbix agent UserParameter timeout.
    # Container uptime is a good proxy for RabbitMQ uptime and is much faster to collect.
    started=$(docker inspect --format='{{.State.StartedAt}}' "$rmq" 2>/dev/null || true)
    if [ -z "$started" ]; then
        echo 0
        return
    fi
    started_epoch=$(date -d "$started" +%s 2>/dev/null || echo 0)
    now_epoch=$(date +%s)
    if [ "$started_epoch" -gt 0 ] && [ "$now_epoch" -ge "$started_epoch" ]; then
        echo $((now_epoch - started_epoch))
    else
        echo 0
    fi
}

redis_info_metric() {
    local section="$1" key="$2" redis result
    redis=$(resolve_container firecrawl-redis-1) || { echo -1; return; }
    result=$(docker exec "$redis" redis-cli INFO "$section" 2>/dev/null | awk -F: -v k="$key" '$1 == k {gsub(/\r/, "", $2); print $2; exit}')
    [ -n "$result" ] && echo "$result" || echo "-1"
}

postgres_ready() {
    local pg result
    pg=$(resolve_container firecrawl-nuq-postgres-1) || { echo 0; return; }
    result=$(docker exec "$pg" pg_isready 2>/dev/null)
    echo "$result" | grep -q "accepting connections" && echo 1 || echo 0
}

api_test_crawl() {
    # Functional scrape probe for Firecrawl v2. Returns 1 on success, 0 on failure.
    # Keep this unauthenticated by default for self-hosted deployments that do not require an API key.
    local result
    result=$(curl -s --connect-timeout 10 --max-time 30 -X POST "${API_URL}/v2/scrape" \
        -H "Content-Type: application/json" \
        -d '{"url":"https://example.com","formats":["markdown"]}' 2>/dev/null || true)
    echo "$result" | grep -q '"success":true' && echo 1 || echo 0
}

case "$1" in
    container.status.*) container_status "${1#container.status.}" ;;
    container.restart_count.*) container_restart_count "${1#container.restart_count.}" ;;
    container.cpu.*) container_cpu "${1#container.cpu.}" ;;
    container.mem_pct.*) container_mem_pct "${1#container.mem_pct.}" ;;
    container.mem_bytes.*) container_mem_bytes "${1#container.mem_bytes.}" ;;
    api.http_code) api_http_code ;;
    api.response_time) api_response_time ;;
    worker.health) worker_health ;;
    rabbitmq.queue_messages.*) queue="${1#rabbitmq.queue_messages.}"; rabbitmq_queue "messages" "${queue//_/.}" ;;
    rabbitmq.queue_consumers.*) queue="${1#rabbitmq.queue_consumers.}"; rabbitmq_queue "consumers" "${queue//_/.}" ;;
    rabbitmq.queue_ready.*) queue="${1#rabbitmq.queue_ready.}"; rabbitmq_queue "ready" "${queue//_/.}" ;;
    rabbitmq.queue_unacked.*) queue="${1#rabbitmq.queue_unacked.}"; rabbitmq_queue "unacked" "${queue//_/.}" ;;
    rabbitmq.uptime) rabbitmq_uptime ;;
    redis.used_memory_bytes) redis_info_metric "memory" "used_memory" ;;
    redis.connected_clients) redis_info_metric "clients" "connected_clients" ;;
    redis.total_commands) redis_info_metric "stats" "total_commands_processed" ;;
    redis.keyspace_hits) redis_info_metric "stats" "keyspace_hits" ;;
    redis.keyspace_misses) redis_info_metric "stats" "keyspace_misses" ;;
    redis.evicted_keys) redis_info_metric "stats" "evicted_keys" ;;
    postgres.ready) postgres_ready ;;
    api.test_crawl) api_test_crawl ;;
    *) echo "UNKNOWN METRIC: $1"; exit 1 ;;
esac
