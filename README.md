# Zabbix Firecrawl Health Monitor

Zabbix template for monitoring the health and performance of a Firecrawl deployment running in Docker containers.

## Overview

This template monitors the following components of a Firecrawl stack:

- **API** — HTTP response code, response time, CPU and memory usage
- **Containers** — Status and restart count for API, PostgreSQL, Playwright, RabbitMQ, and Redis
- **PostgreSQL** — Readiness check
- **RabbitMQ** — Queue depth, consumers, unacked messages, uptime
- **Redis** — Memory, connected clients, keyspace hits/misses, evictions, total commands
- **Worker** — Health endpoint check

The monitor script resolves Docker Compose containers by Compose labels where possible, rather than relying only on exact container names. This avoids false failures after Compose recreates containers with prefixed names such as `<id>_firecrawl-rabbitmq-1`.

## Template Contents

| Component       | Items                                              | Triggers                                                  |
| --------------- | -------------------------------------------------- | --------------------------------------------------------- |
| API             | HTTP code, response time                           | 5xx alert, response time > 10s, container not running     |
| Containers (x5) | CPU, memory, status, restart count                 | container not running                                     |
| PostgreSQL      | Readiness                                          | not ready, container not running                          |
| RabbitMQ        | Queue messages, consumers, unacked, uptime         | backlog > 1000, container not running                     |
| Redis           | Memory, clients, hits, misses, evictions, commands | evictions detected, container not running                 |
| Worker          | Health check                                       | unhealthy                                                 |

**Totals:** 33 items, 11 triggers, 4 graphs

## Prerequisites

- Zabbix server 7.0+
- Zabbix agent 2 on the monitored host
- Docker installed and running
- The `zabbix` user must be a member of the `docker` group
- Firecrawl deployed via Docker Compose with the default project name `firecrawl`, or set `FIRECRAWL_COMPOSE_PROJECT` for the monitor script environment

## Installation

### 1. Install the monitoring script

Copy the external script to the Zabbix agent host:

```bash
sudo cp scripts/firecrawl_monitor.sh /etc/zabbix/externalscripts/firecrawl_monitor.sh
sudo chmod +x /etc/zabbix/externalscripts/firecrawl_monitor.sh
sudo chown root:root /etc/zabbix/externalscripts/firecrawl_monitor.sh
```

### 2. Configure the Zabbix agent

Copy the userparameter configuration:

```bash
sudo cp conf/userparameter-firecrawl.conf /etc/zabbix/zabbix_agent2.d/userparameter-firecrawl.conf
```

### 3. Add zabbix user to docker group

```bash
sudo usermod -aG docker zabbix
```

### 4. Restart the Zabbix agent

```bash
sudo systemctl restart zabbix-agent2
```

## Configuration

The script supports these optional environment variables:

| Variable | Default | Purpose |
| --- | --- | --- |
| `FIRECRAWL_COMPOSE_PROJECT` | `firecrawl` | Docker Compose project label used to resolve containers |
| `FIRECRAWL_API_URL` | `http://localhost:3002` | Firecrawl API base URL for HTTP checks |

The template keeps historical item keys such as `firecrawl.container.status[firecrawl-rabbitmq-1]` for compatibility, but the script maps those logical names to current Docker Compose service containers using labels like:

```bash
docker ps -q \
  --filter label=com.docker.compose.project=firecrawl \
  --filter label=com.docker.compose.service=rabbitmq
```

## Validation

After installation, run a few checks locally on the monitored host:

```bash
/etc/zabbix/externalscripts/firecrawl_monitor.sh worker.health
/etc/zabbix/externalscripts/firecrawl_monitor.sh postgres.ready
/etc/zabbix/externalscripts/firecrawl_monitor.sh container.status.firecrawl-rabbitmq-1
/etc/zabbix/externalscripts/firecrawl_monitor.sh rabbitmq.uptime
/etc/zabbix/externalscripts/firecrawl_monitor.sh api.test_crawl
```

Expected healthy values:

- `worker.health` returns `1`
- `postgres.ready` returns `1`
- `container.status.*` returns `1` for running containers
- `rabbitmq.uptime` returns a non-negative integer
- `api.test_crawl` returns `1` when a functional `/v2/scrape` request succeeds

## Graphs

The template includes 4 pre-configured graphs:

- **Container CPU Usage** — CPU for API, Redis, and RabbitMQ containers
- **Container Memory Usage** — Memory for API and RabbitMQ containers
- **RabbitMQ Queue Depth** — Message counts for extract_jobs, extract_dlq, and nuq_queue_scrape_prefetch queues
- **Redis Memory Usage** — Redis used memory over time

## License

MIT License — see [LICENSE](LICENSE) for details.
