# telemetry-error-tail.jq — error_tail for a hook record whose guard failed.
#
# _hook_telemetry_exit (lib/agentguard/hook-record.sh) reads this file only for
# a hook record that has an error tail (a guard hook that failed internally)
# and wraps the record program _HOOK_TELEMETRY_JQ:
#
#   <these defs> <record program> | add_error_tail
#
# It lives in its own file, read only on that branch, so no other record's
# shell or jq parses it. Reads the record program's --arg values $error_tail
# and $tail_first.
#
#   capbytes($n): at most $n UTF-8 bytes, cut on a character boundary. jq
#     counts bytes on every platform; Bash cannot, because Android libc treats
#     even the C locale as UTF-8. A string of $n characters has at least $n
#     bytes, and dropping ceil(excess / 4) characters per pass never
#     overshoots by more than three.
#   captail($n; $first): fit the lines into $n bytes in priority order: the
#     first line when it holds the kept internal error ($first), then the
#     last line (where a fatal Bash error lands), then the rest newest first.
#     Other lines are trimmed before an error is.
def capbytes($n):
  .[:$n] | until(utf8bytelength <= $n; .[:length - (((utf8bytelength - $n) + 3) / 4 | floor)]);
def captail($n; $first):
  split("\n") as $l | ($l | length) as $k
  | ((if $first and $k > 1 then [0] else [] end) + [$k - 1] + [range($k - 2; 0; -1)]
     + (if ($first | not) and $k > 1 then [0] else [] end)) as $order
  | reduce $order[] as $i ({b: ($n - $k + 1), o: []};
      .b as $b | ($l[$i] | capbytes([$b, 0] | max)) as $s
      | .o[$i] = $s | .b = $b - ($s | utf8bytelength))
  | .o | join("\n");
def add_error_tail:
  . + {error_tail: ($error_tail | captail(1024; $tail_first))};
