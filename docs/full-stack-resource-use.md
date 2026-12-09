# Resource use of full-stack Aam Digital instances

Measured in December 2026 on production Docker Compose servers set up with this repository.

## Summary

- A full-stack instance (app, CouchDB, replication-backend, aam-backend-service and SQS) uses **about 1 GB of RAM** in steady state. The highest use of its containers adds up to 1.25 GB typically and 2.5 GB at most.
- **Memory is the only constraint that matters.** A full-stack instance averages 0.035 CPU cores, and every container is close to idle.
- **CouchDB and SQS have fixed costs.** CouchDB memory barely follows data size. SQS uses a flat ~440 MB however much data the instance has.
- **A 32 GB server holds about 20–25 full-stack instances** with headroom.

## What was measured

Several dozen instances on 16 and 32 GB servers, nearly all of them `full-stack` and a few `with-permissions`. Most containers had run about 2 days at the time of measurement.

For each container, [`scripts/measure-resources.sh`](../scripts/measure-resources.sh) read the kernel's per-container accounting:

- **Memory:** the highest use since the container started, and current use.
- **CPU:** total CPU time divided by uptime, giving average cores.
- **Disk:** the size of each instance's data folders.

[`scripts/summarize-resources.py`](../scripts/summarize-resources.py) combined the results. Run both again for newer figures; `--help` shows how. Short bursts are averaged out of the CPU figures, and peaks that happen weekly or monthly may not be included.

## Per service

Memory is each container's highest use since it started.

| Service | Memory median | p95 | max | CPU median (cores) | p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| app (nginx, static frontend) | 16 MB | 22 MB | 32 MB | 0.000 | 0.000 |
| CouchDB | 168 MB | 436 MB | 1273 MB | 0.031 | 0.038 |
| replication-backend | 111 MB | 294 MB | 325 MB | 0.000 | 0.004 |
| aam-backend-service | 455 MB | 564 MB | 600 MB | 0.003 | 0.004 |
| SQS | 438 MB | 441 MB | 446 MB | 0.000 | 0.000 |

- **aam-backend-service** is a Java service, and `docker-compose.yml` sets no heap size for it. Java's default lets the heap grow to 25% of the server's RAM, about 7.8 GB on a 32 GB server. The ~500 MB measured is what mostly idle instances use, not a ceiling.
- **CouchDB memory hardly depends on data size.** A linear fit gives *peak MB ≈ 216 + 0.056 × data MB* with r = 0.34, so the base cost dominates.
- **CPU:** one backend container that had just restarted, and was still starting up, is left out of the CPU figures.

## Per instance

These figures add up all of an instance's containers.

| Profile | Memory now (median) | Highest memory, summed (median / p95 / max) | CPU (median) | CouchDB disk (median / max) | SQS disk (median / max) |
| --- | ---: | ---: | ---: | ---: | ---: |
| full-stack | **985 MB** | 1250 / 1630 / 2485 MB | 0.035 cores | 50 MB / 7.8 GB | 2 MB / 2.0 GB |
| with-permissions (small sample) | 221 MB | 267 / 683 / 683 MB | 0.026 cores | 22 MB / 324 MB | – |

- **Adding up the highest figures overstates actual use,** because an instance's containers don't all reach their highs at the same time. Use the current figure for capacity and the summed highs for headroom.
- **CouchDB disk includes the backend's own state database.** That database currently grows with bulk writes ([aam-services#264](https://github.com/Aam-Digital/aam-services/issues/264)), so the larger CouchDB disk figures may be partly that growth rather than user data.

## Per server

Across the servers measured, used RAM divided by the number of instances is **~1.07 GB per instance**. This includes each server's share of the OS, the reverse proxy and Keycloak. Shared services used:

| Shared service | Memory (highest) | Where |
| --- | ---: | --- |
| Reverse proxy (SWAG) | 190–260 MB | one per server |
| Keycloak | 1.4 GB | once, for all instances |
| Postgres (Keycloak's database) | 126 MB | once |

**Capacity rule of thumb:** after about 3 GB for the OS and shared services, a 32 GB server holds about **20–25 full-stack instances** with headroom.

## Suggested Kubernetes requests and limits

For running the same services on Kubernetes, these values follow from the medians and highs above. The request is what the scheduler reserves for a container; the limit is the most it may use.

| Container | Request (CPU, memory) | Limit (CPU, memory) |
| --- | --- | --- |
| app | 10m, 32Mi | 100m, 64Mi |
| CouchDB | 50m, 256Mi | 2, 2Gi |
| replication-backend | 20m, 128Mi | 500m, 512Mi |
| aam-backend-service | 20m, 512Mi | 1, 1Gi |
| SQS | 20m, 512Mi | 1, 1Gi |
| **Total per full-stack instance** | **120m, ~1.4Gi** | |

- **aam-backend-service needs a heap setting.** Inside a container with a 1 Gi limit, Java's default allows only a 256 MB heap, far less than it may use on Docker today. Setting `JAVA_TOOL_OPTIONS=-XX:MaxRAMPercentage=70` allows about 700 MB of heap and leaves room for the rest of the process.
- **SQS needs its full ~440 MB reserved.** With a smaller request, the scheduler could place more SQS containers on a node than the node can hold.
- **Cluster sizing:** with these requests, every 10 full-stack instances reserve about 14 GiB of memory, plus what Kubernetes and its storage and monitoring need on each node.

## Limitations

- **Short window.** About 2 days of history: rare peaks (bulk imports, reports run monthly, compaction of large databases) may be missing. A repeat measurement after a few weeks of uptime, with burst sampling (`SAMPLES=…`), would tighten the figures.
- **Mostly idle usage.** The backend's memory under heavy reporting or notification load has not been observed.
