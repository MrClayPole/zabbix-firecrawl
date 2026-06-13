# Zabbix Firecrawl Health Monitor

Zabbix template for monitoring the health and performance of a Firecrawl deployment running in Docker containers.

## Overview

This template monitors the following components of a Firecrawl stack:

- **API** — HTTP response code, response time, CPU and memory usage
- **Containers** — Status and restart count for all 5 containers (API, PostgreSQL, Playwright, RabbitMQ, Redis)
- **PostgreSQL** — Readiness check
- **RabbitMQ** — Queue depth, consumers, unacked messages, uptime
- **Redis** — Memory, connected clients, keyspace hits/misses, evictions, total commands
- **Worker** — Health endpoint check

## Template Contents

| Component       | Items                                              | Triggers                       |
| --------------- | -------------------------------------------------- | ------------------------------ |
| API             | HTTP code, response time                           | 5xx alert, response time > 10s |
| Containers (x5) | CPU, memory, status, restart count                 | —                              |
| PostgreSQL      | Readiness                                          | Not ready alert                |
| RabbitMQ        | Queue messages, consumers, unacked, uptime         | Backlog > 1000 alert           |
| Redis           | Memory, clients, hits, misses, evictions, commands | Evictions detected alert       |
| Worker          | Health check                                       | Unhealthy alert                |

**Totals:** 33 items, 6 triggers, 4 graphs

## Prerequisites

- Zabbix server 7.0+
- Zabbix agent 2 on the monitored host
- Docker installed and running
- The `zabbix` user must be a member of the `docker` group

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

## Graphs

The template includes 4 pre-configured graphs:

- **Container CPU Usage** — CPU for API, Redis, and RabbitMQ containers
- **Container Memory Usage** — Memory for API and RabbitMQ containers
- **RabbitMQ Queue Depth** — Message counts for extract_jobs, extract_dlq, and nuq_queue_scrape_prefetch queues
- **Redis Memory Usage** — Redis used memory over time

# 

## License

MIT License — see [LICENSE](LICENSE) for details.
