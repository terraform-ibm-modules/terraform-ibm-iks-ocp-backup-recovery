## Protection Policies Variable (`policies`)

The `policies` variable is a `list(object({...}))` that defines the protection policies to look up or create on the IBM Cloud Backup and Recovery Service (BRS) instance.

### Main Policy Modes

| Policy Mode | `create_new_policy` | `schedule` | `retention` | Description |
|---|---|---|---|---|
| **Existing** | `false` (default) | **must be omitted / `null`** | **must be omitted / `null`** | Look up a pre-existing policy on the BRS instance by `name` (for example, `"Basic"`). |
| **Custom** | `true` | **required** | **required** | Create a new custom policy with the specified schedule, retention, and optional advanced blocks. |

### Validation Rules (Enforced at Plan Time)

1. **Non-empty unique names:** Every policy must have a non-empty `name`, and policy names must be unique within `policies`.
2. **Existing vs. Custom (`create_new_policy`):**
   - When `create_new_policy = false` (default), both `schedule` and `retention` must be omitted/`null`.
   - When `create_new_policy = true`, both `schedule` and `retention` must be provided.
3. **Matching schedule sub-block:** When `schedule` is set, its sub-block must match `schedule.unit` (`Minutes` -> `minute_schedule`, `Hours` -> `hour_schedule`, `Days` -> `day_schedule`, `Weeks` -> `week_schedule`, `Months` -> `month_schedule`, `Years` -> `year_schedule`).
4. **WORM / DataLock consistency (Rule 4b):** If `retention.data_lock_config` (WORM) is enabled on a policy, every entry in `extended_retention` on that same policy must also specify `retention.data_lock_config`.
5. **Auto-Protect linkage:** When `enable_auto_protect = true` (outside `connected_component` mode), `auto_protect_policy_name` must match the `name` of an entry in `policies`.

---

### Optional Advanced Policy Attributes

| Attribute | Purpose |
|---|---|
| **`blackout_window`** | Define maintenance/peak windows when backups must **not** start. |
| **`run_timeouts`** | Cap maximum duration (`timeout_mins`) for backup runs (`kRegular`, `kFull`, `kLog`, `kSystem`) to prevent hung jobs. |
| **`extended_retention`** | Retain periodic snapshots (for example, weekly or monthly) longer than the base `retention` period. |
| **`retry_options`** | Configure retry count and retry interval when a backup run fails. |
| **`cascaded_targets_config`** | Configure secondary replication (`replication_targets`), external archival (`archival_targets`), or cloud spin (`cloud_spin_targets`). |

---

### Examples

#### 1. Using an Existing Policy (Default / Quick Start)

```hcl
policies = [
  {
    name              = "Basic"
    create_new_policy = false
  }
]
```

#### 2. Every 4 Hours + Keep 31 Days

```hcl
policies = [
  {
    name              = "frequent-daily"
    create_new_policy = true

    schedule = {
      unit = "Hours"
      hour_schedule = {
        frequency = 4
      }
    }

    retention = {
      duration = 31
      unit     = "Days"
    }

    use_default_backup_target = true
  }
]
```

#### 3. Daily Backup + Keep for 12 Weeks

```hcl
policies = [
  {
    name              = "daily-12w"
    create_new_policy = true

    schedule = {
      unit = "Days"
      day_schedule = {
        frequency = 1
      }
    }

    retention = {
      duration = 12
      unit     = "Weeks"
    }
  }
]
```

#### 4. Weekly (Every Sunday) + WORM Compliance Lock + Extended Retention

When `retention.data_lock_config` is enabled, any `extended_retention` entry must also define `retention.data_lock_config` (Rule 4b):

```hcl
policies = [
  {
    name              = "weekly-compliance-critical"
    create_new_policy = true

    schedule = {
      unit = "Weeks"
      week_schedule = {
        day_of_week = ["Sunday"]
      }
    }

    retention = {
      duration = 7
      unit     = "Years"

      data_lock_config = {
        mode                           = "Compliance"
        unit                           = "Years"
        duration                       = 7
        enable_worm_on_external_target = true
      }
    }

    extended_retention = [
      {
        schedule = {
          unit      = "Months"
          frequency = 1
        }
        retention = {
          duration = 7
          unit     = "Years"
          data_lock_config = {
            mode                           = "Compliance"
            unit                           = "Years"
            duration                       = 7
            enable_worm_on_external_target = true
          }
        }
        run_type = "Regular"
      }
    ]
  }
]
```

#### 5. Monthly (First Day of Month) + 10-Year Retention

```hcl
policies = [
  {
    name              = "monthly-critical"
    create_new_policy = true

    schedule = {
      unit = "Months"
      month_schedule = {
        day_of_month = 1
      }
    }

    retention = {
      duration = 10
      unit     = "Years"
    }
  }
]
```

#### 6. Advanced: Blackout Windows, Run Timeouts & Extended Retention (Non-WORM)

```hcl
policies = [
  {
    name              = "advanced-production-policy"
    create_new_policy = true

    schedule = {
      unit = "Hours"
      hour_schedule = {
        frequency = 4
      }
    }

    retention = {
      duration = 30
      unit     = "Days"
    }

    # Do not start backups during Monday morning maintenance
    blackout_window = [
      {
        day        = "Monday"
        start_time = { hour = 8, minute = 0, time_zone = "UTC" }
        end_time   = { hour = 12, minute = 0, time_zone = "UTC" }
      }
    ]

    # Cap regular backup run duration at 2 hours
    run_timeouts = [
      {
        timeout_mins = 120
        backup_type  = "kRegular"
      }
    ]

    # Keep a monthly snapshot for 2 years
    extended_retention = [
      {
        schedule  = { unit = "Months", frequency = 1 }
        retention = { duration = 2, unit = "Years" }
        run_type  = "Regular"
      }
    ]
  }
]
```

### Quick Reference Table — Schedule Units

| `schedule.unit` | Matching Sub-block | Key Fields | Typical Use-case |
|---|---|---|---|
| `Minutes` | `minute_schedule` | `frequency` | High-frequency backups |
| `Hours` | `hour_schedule` | `frequency` | Common periodic backups (4h, 6h, 12h) |
| `Days` | `day_schedule` | `frequency` | Daily backups |
| `Weeks` | `week_schedule` | `day_of_week` | Weekly snapshots |
| `Months` | `month_schedule` | `day_of_month` or `day_of_week` + `week_of_month` | Monthly long-term archival |
| `Years` | `year_schedule` | `day_of_year` | Yearly compliance snapshots |

### Policy Best Practices

- Start with an existing policy (`create_new_policy = false`) when suitable.
- Set `create_new_policy = true` together with both `schedule` and `retention` for custom policies.
- Use `blackout_window` to avoid running backups during peak traffic windows.
- Use `extended_retention` instead of retaining every incremental backup for years.
- When using WORM (`data_lock_config`), set `data_lock_config` on both the base `retention` and every `extended_retention` entry.
- Reference: [IBM Cloud Backup and Recovery Policy Creation](https://cloud.ibm.com/docs/backup-recovery?topic=backup-recovery-baas-policy-creation)
