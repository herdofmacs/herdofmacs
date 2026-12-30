# Unreleased

## herdofmacs-temperature-alerts-changed-5

Temperature alerts follow new rules, and some names in the reports change. No setting brings the old
rules back.

| Reading | 0.6.0 | From this release on |
|---|---|---|
| Chip | Degraded when the hottest sensor reaches 85 °C, critical from 95 °C | Degraded when the average reaches 85 °C. Critical when the hottest sensor reaches 95 °C, as before |
| CPU cores | No alert | Degraded from 105 °C, critical from 110 °C |
| GPU | No alert | Degraded from 90 °C, critical from 95 °C |
| SSD | No alert | Degraded from 70 °C, critical from 80 °C |
| Battery | No alert | Degraded from 45 °C, critical from 55 °C |

The alerts for cores, GPU, SSD and battery need two checks in a row at the limit. The alerts that
`tempwatch.warn_avg` sets are the same as before.

### Where

Scripts, cron jobs and status bar tools that read the output of `herd status`, `detail`, `history`,
`thermal` or `healthcheck`, and anything that acts on a Mac being `DEGRADED`.

### Detect

Add the folders that hold your own scripts:

```shell
grep -rnIE 'herd (command )?(status|detail|history|thermal|healthcheck)' ~/.zshrc ~/.bashrc ~/.bash_profile ~/.config ~/.local/bin 2>/dev/null
```

### Review

Check what each caller reads:

| Output | 0.6.0 | From this release on |
|---|---|---|
| Chip problem | `CPU temperature · 88 °C · normal: below 85, critical from 95` | `Chip average temperature · 86 °C · normal: below 85`, or `Chip temperature · 96 °C · normal: below 95` |
| Average of the chip | `Die °C` | `Chip avg °C` |
| Hottest sensor of the chip | `Hottest °C` | `Chip hottest °C`. `Hottest °C` is now the title of a new table with the hottest parts |
| Chip line of `healthcheck` | `CPU die: avg 41.20°C / max 44.10°C` | `Chip: average 41.20°C / hottest sensor 44.10°C`, then one line for each known part |

A correct caller uses the new names, and does not expect `DEGRADED` when one chip sensor passes
85 °C.
