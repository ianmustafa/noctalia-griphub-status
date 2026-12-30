local function assertEqual(actual, expected, message)
  if actual ~= expected then
    error((message or "values differ") .. ": got " .. tostring(actual) .. ", expected " .. tostring(expected), 2)
  end
end
local function assertNil(value, message) assertEqual(value, nil, message) end

package.path = "./?.lua;./?.luau;" .. package.path
package.preload["./observer_format.luau"] = function() return dofile("observer_format.luau") end
local Format = require("./observer_format.luau")

assertEqual(Format.format_count(1234567), "1,234,567", "counts use grouping commas")
assertEqual(Format.format_count(0), "0", "zero is displayed when fetched")
assertNil(Format.format_count(nil), "missing count stays unavailable")
assertNil(Format.format_count("not-a-number"), "malformed count stays unavailable")

assertEqual(Format.format_tokens(999), "999", "small tokens")
assertEqual(Format.format_tokens(1500), "1.5k", "thousand tokens")
assertEqual(Format.format_tokens(2500000), "2.5M", "million tokens")
assertNil(Format.format_tokens(nil), "missing tokens unavailable")

assertEqual(Format.format_cost(0), "$0.00", "zero fetched cost")
assertEqual(Format.format_cost(0.0042), "$0.0042", "sub-cent cost keeps precision")
assertEqual(Format.format_cost(0.125), "$0.125", "fractional dollar cost")
assertEqual(Format.format_cost(12.5), "$12.50", "whole dollar cost")
assertNil(Format.format_cost(nil), "missing cost unavailable")

assertEqual(Format.format_quota_num(1000), "1,000", "integral quota grouping")
assertEqual(Format.format_quota_num(12.340), "12.34", "fractional quota trimmed")
assertNil(Format.format_quota_num(nil), "missing quota number unavailable")

local function assertQuotaWindowOrder(provider, ids, expected)
  local quotas = {}
  for index, id in ipairs(ids) do quotas[index] = { id = id } end
  local ordered = Format.ordered_quotas(quotas, provider)
  for index, id in ipairs(expected) do assertEqual(ordered[index].id, id, provider .. " quota window order") end
  for index, id in ipairs(ids) do assertEqual(quotas[index].id, id, "original order is unchanged") end
end
assertQuotaWindowOrder("opencode-go", { "Monthly", "Rolling", "Weekly" }, { "Rolling", "Weekly", "Monthly" })
assertQuotaWindowOrder("commandcode", { "unknown-z", "Credits", "Weekly", "Session (5h)", "unknown-a" },
  { "Session (5h)", "Weekly", "Credits", "unknown-z", "unknown-a" })
assertQuotaWindowOrder("codex", { "review_weekly", "weekly", "session", "review_session" },
  { "session", "review_session", "review_weekly", "weekly" })
assertQuotaWindowOrder("minimax", { "MiniMax A (7d)", "MiniMax B (5h)", "MiniMax A (5 hours)", "MiniMax B (7 days)" },
  { "MiniMax B (5h)", "MiniMax A (5 hours)", "MiniMax A (7d)", "MiniMax B (7 days)" })
assertQuotaWindowOrder("custom", { "1h30m", "1.5h", "1h 30m", "75 min", "2 minutes", "90s", "2h" },
  { "90s", "2 minutes", "75 min", "1h30m", "1.5h", "1h 30m", "2h" })
assertQuotaWindowOrder("synthetic", { "Credits", "Weekly" }, { "Weekly", "Credits" })

assertEqual(Format.provider_label("claude-gpt"), "Claude Gpt", "provider IDs become labels")
assertEqual(Format.provider_label("openai"), "Openai", "single word provider label")
assertEqual(Format.short_model("antigravity/claude-sonnet"), "claude-sonnet", "provider prefix stripped")
assertEqual(Format.short_model("plain-model"), "plain-model", "model without prefix unchanged")
assertEqual(Format.short_model(""), "", "empty model stays empty")

local epoch = 1767000000
local iso = os.date("!%Y-%m-%dT%H:%M:%SZ", epoch)
assertEqual(Format.parse_iso_epoch(iso), epoch, "UTC ISO timestamp parses to epoch")
assertNil(Format.parse_iso_epoch("not-a-date"), "invalid timestamp is not a number")
assertNil(Format.parse_iso_epoch(""), "empty timestamp is not a number")

assertEqual(Format.ago_bucket(iso, epoch + 5).key, "just_now", "just now bucket")
assertEqual(Format.ago_bucket(iso, epoch + 25).key, "seconds_ago", "seconds bucket")
assertEqual(Format.ago_bucket(iso, epoch + 25).count, 25, "seconds count")
assertEqual(Format.ago_bucket(iso, epoch + 125).key, "minutes_ago", "minutes bucket")
assertEqual(Format.ago_bucket(iso, epoch + 125).count, 2, "minutes count")
assertEqual(Format.ago_bucket(iso, epoch + 7205).key, "hours_ago", "hours bucket")
assertEqual(Format.ago_bucket(iso, epoch + 7205).count, 2, "hours count")
assertEqual(Format.ago_bucket(iso, epoch + 172800).key, "days_ago", "days bucket")
assertEqual(Format.ago_bucket(iso, epoch + 172800).count, 2, "days count")
assertNil(Format.ago_bucket("bad", epoch), "invalid timestamp has no ago bucket")

assertEqual(Format.format_countdown(iso, epoch - 9000), "in 2h 30m", "hour/minute countdown")
assertEqual(Format.format_countdown(iso, epoch - 90060), "in 1d 1h", "day/hour countdown")
assertEqual(Format.format_countdown(iso, epoch - 90), "in 1m", "minute countdown")
assertEqual(Format.format_countdown(iso, epoch + 1), "now", "past reset is now")
assertEqual(Format.format_countdown("", epoch), "", "missing reset has no countdown")

print("observer format tests passed")
