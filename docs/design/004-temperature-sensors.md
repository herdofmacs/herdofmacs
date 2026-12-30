# 004: Every temperature sensor, with a guess at what it measures

- **Status:** Approved and implemented.
- **Date:** 2026-12-30
- **Related:** [design 001](001-swift-cli.md)

## Goal

One build shows and watches the useful temperatures on any Apple Silicon Mac, without settings per Mac.

Macs differ in which sensors they have. A MacBook Pro M1 Max has 246 of them and no `Ta0p`, which a
Mac mini M4 has. Apple documents none of them, and one key can change meaning: in the list of the
open source app [Stats](https://github.com/exelban/stats), `Tp09` is an efficiency core on M1 and a
performance core on M2.

Not goals: limits in config.yaml, learned limits, and guesses for sensors that nobody has named.

## Design

| Table | Fields | Holds |
|---|---|---|
| `sensors` | `id`, `source` (`smc` or `hid`), `key` | Each sensor once |
| `sensor_readings` | `time`, `sensor`, `value` | Every sensor at every health check, for 7 days |
| `health_daily` | The existing fields | One row per sensor and day after that, with the metric `smc:TaLP` |

- A day of readings takes about 8 MB.
- `SensorMap` in `Sensors.swift` maps a key to a part for each chip generation. The database holds no
  guesses, so a better guess also applies to stored readings.
- A chip that is not in the list still gets the parts that every Mac shares: battery, SSD, Wi-Fi and airflow.
- Only parts in the table below alert, and only when two checks in a row are at the limit. Other
  sensors are stored and shown.

| Part | Degraded | Critical |
|---|---|---|
| CPU cores, GPU | 90 °C | 95 °C |
| SSD | 70 °C | 80 °C |
| Battery | 45 °C | 55 °C |

The limits are choices, not Apple's numbers. The older rules for the `tdie` sensors and for thermal pressure stay.

## Alternatives

- **One column per sensor:** needs a new column for each Mac model. Rejected.
- **One JSON value per check:** 6 MB a day, but every question about one sensor has to parse all of them. Rejected.
- **Limits learned from each Mac's history:** need about a week of readings and alert on a hot day. Rejected.

## Measurements

MacBook Pro M1 Max on AC power, one run each, in °C:

| | 6 busy cores, 2 minutes | All cores and the GPU, 4 minutes |
|---|---|---|
| Hottest CPU core | 86 | 90 |
| Hottest GPU sensor | 70 | 81 |
| Hottest `tdie` sensor | 49 | 59 |
| `TaLP`, `TaRF` (airflow) | 49, 51 | 57, 59 |

`TCMz` read up to 5 °C more than the hottest core. Its meaning is unknown, so it has no part.
Five sensors never changed.
