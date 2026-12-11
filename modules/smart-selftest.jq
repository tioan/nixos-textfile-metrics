# smartctl -j -c -l selftest <disk> -> the disk's self-test metrics, with
# --arg d <device label>.
#
# ATA: ata_smart_data.self_test.status 241-255 = in progress, the log's
# type 1/129 short, 2/130 extended (offline/captive). NVMe:
# current_self_test_operation != 0 = in progress, self_test_code 1 short,
# 2 extended, self_test_result 0 = completed without error. Newest entry
# first in both logs. Both logs count power-on hours; the metric has seconds.
# HELP and TYPE are in smart-selftest-help.prom, written once per run.
def kind: if . % 128 == 1 then "short" elif . % 128 == 2 then "extended" else "other" end;
def lbl($t): "{device=\"\($d)\",test=\"\($t)\"}";
if .nvme_self_test_log then
  (.nvme_self_test_log as $l
    | "smart_selftest_running{device=\"\($d)\"} \(if $l.current_self_test_operation.value != 0 then 1 else 0 end)",
      ($l.table // [] | group_by(.self_test_code.value | kind)[] | .[0]
        | (.self_test_code.value | kind) as $t
        | "smart_selftest_last_passed\(lbl($t)) \(if .self_test_result.value == 0 then 1 else 0 end)",
          "smart_selftest_last_power_on_seconds\(lbl($t)) \(.power_on_hours * 3600)"))
else
  "smart_selftest_running{device=\"\($d)\"} \(if (.ata_smart_data.self_test.status.value // 0) >= 241 then 1 else 0 end)",
  (.ata_smart_self_test_log.standard.table // [] | group_by(.type.value | kind)[] | .[0]
    | (.type.value | kind) as $t
    | "smart_selftest_last_passed\(lbl($t)) \(if .status.passed then 1 else 0 end)",
      "smart_selftest_last_power_on_seconds\(lbl($t)) \(.lifetime_hours * 3600)")
end
