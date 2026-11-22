# The parser behind s3-upload-metrics.nix, on its own so the parser test
# can run it against sample logs:
#
#   s3-upload-metrics <buckets as JSON {bucket: key prefix}> <logs as JSON list>
#
# prints the metrics to stdout.
{ pkgs, prefix }:
pkgs.writers.writePython3 "s3-upload-metrics" { flakeIgnore = [ "E501" ]; } ''
  import json
  import re
  import sys
  import time
  from datetime import datetime

  buckets = json.loads(sys.argv[1])
  logs = json.loads(sys.argv[2])
  line_re = re.compile(r'\[([^\]]+)\] "PUT /([^/ ]+)/([^ ?]*)(\?[^ ]*)? HTTP/[^"]*" 2\d\d ')

  now = time.time()
  day = {b: 0 for b in buckets}
  last = {b: 0 for b in buckets}
  for path in logs:
      try:
          log = open(path, errors="replace")
      except FileNotFoundError:
          continue
      with log:
          for line in log:
              m = line_re.search(line)
              if not m or m.group(2) not in buckets:
                  continue
              bucket, key, query = m.group(2), m.group(3), m.group(4) or ""
              if not key.startswith(buckets[bucket]) or "partNumber" in query:
                  continue
              ts = datetime.strptime(m.group(1), "%d/%b/%Y:%H:%M:%S %z").timestamp()
              last[bucket] = max(last[bucket], ts)
              if now - ts < 86400:
                  day[bucket] += 1

  # To stdout: modules/textfile-metrics.nix writes the file atomically.
  f = sys.stdout
  f.write("# HELP ${prefix}s3_new_objects_24h Objects received per backup bucket in the last 24 h.\n")
  f.write("# TYPE ${prefix}s3_new_objects_24h gauge\n")
  for b in sorted(buckets):
      f.write(f'${prefix}s3_new_objects_24h{{bucket="{b}"}} {day[b]}\n')
  f.write("# HELP ${prefix}s3_last_new_object_timestamp_seconds Newest object received per backup bucket.\n")
  f.write("# TYPE ${prefix}s3_last_new_object_timestamp_seconds gauge\n")
  for b in sorted(buckets):
      f.write(f'${prefix}s3_last_new_object_timestamp_seconds{{bucket="{b}"}} {last[b]:.0f}\n')
''
