# telemetry-trim.jq — size bounds for a large AgentGuard telemetry event record.
#
# _hook_telemetry_exit (lib/agentguard/hook-record.sh) runs the record program
# _HOOK_TELEMETRY_JQ unchanged for every record that cannot need these bounds
# (every hook record and nearly every event record). Only for an event payload
# longer than a cap does it read this file and wrap the record program:
#
#   <this def> <raw payload> as $raw | (<record program>) | trim_record($raw)
#
# It lives in its own file, read only on that branch, to keep the hot path at
# main's cost: jq compiles every builtin a program names on each run (about
# 3 ms for the ones below), and bash parses all of hook-record.sh for every
# record. Reads the record program's --arg values $kind, $field_max, and $max.
#
# Strings longer than $field_max under the payload's tool output, tool input,
# or prompt keys keep their first 3/4 and last 1/4 of that size, and the record
# lists each trimmed path with its original length. Covering inputs and
# prompts too keeps a large Write or prompt a parseable record instead of an
# unparsed prefix under the payload cap. Then the payload cap is a backstop on
# what remains: a payload still longer keeps a prefix of its text (the original
# text when nothing was trimmed) and records its original length. A record the
# shell already cut to a prefix passes through unchanged.
def trim_record($raw):
  if .kind != "event" or .payload_truncated_chars != null then . else
    .payload as $payload
    | ($raw | length) as $rawlen
    | ($field_max | tonumber) as $fmax
    | ($max | tonumber) as $max
    | (if $fmax > 0 and $rawlen > $fmax and ($payload | type) == "object" then
         [$payload | path((.tool_response, .toolResponse, .tool_result, .toolResult,
             .tool_output, .toolOutput, .tool_input, .toolInput, .prompt, .userPrompt)
           | .. | strings | select(length > $fmax))]
       else [] end) as $long
    | ($fmax - ($fmax * 3 / 4 | floor)) as $tail
    | (reduce $long[] as $at ($payload;
         setpath($at; getpath($at) | .[:$fmax - $tail] + .[-$tail:]))) as $trimmed
    | [$long[] as $at | {path: $at, chars: ($payload | getpath($at) | length)}] as $trims
    | (if $rawlen <= $max then null
       else (if $long == [] then $raw else $trimmed | tojson end) as $text
         | if ($text | length) <= $max then null
           elif $max == 0 then {chars: $rawlen, payload: null}
           else {chars: $rawlen, payload: {unparsed: $text[:$max]}} end
       end) as $cut
    # Re-added last, so `payload` stays the final key as in every record.
    | del(.payload)
    | . + (if $trims == [] then {} else {payload_trimmed: $trims} end)
      + (if $cut then {payload_truncated_chars: $cut.chars, payload: $cut.payload}
         else {payload: $trimmed} end)
  end;
