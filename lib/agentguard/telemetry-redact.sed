# telemetry-redact.sed — replace credentials in an AgentGuard telemetry record.
#
# _hook_telemetry_redact (lib/agentguard/hook-record.sh) runs this as
# `LC_ALL=C sed -E -f` over a record's text before it is written, and only when
# a cheap literal check found one of the prefixes below. A new rule needs its
# literal in _HOOK_CREDENTIAL_LITERALS there too.
#
# Only well-known, self-identifying formats are listed: a rule that guessed at
# random-looking text would damage the trail. Each keeps the prefix, so a
# reader sees what was there: `ghp_[redacted]`.
#
# The text is raw JSON or a plain field, so
#   - a match never ends in an unpaired backslash and the replacement needs no
#     escaping, which keeps the JSON valid;
#   - "start of a word" also means right after a JSON escape (\n, \u001b), a
#     URL escape (%3D) or a terminal color code, whose last letter would
#     otherwise look like part of the word before a token. A `-` before it is
#     a removed line in a diff.

# GitHub. The dotted tail covers app tokens that embed a JWT.
s/(gh[pousr]_)[A-Za-z0-9_]{20,}(\.[A-Za-z0-9_-]{20,})*/\1[redacted]/g
s/(github_pat_)[A-Za-z0-9_]{20,}/\1[redacted]/g
# GitLab, Slack, Stripe, PyPI.
s/(glpat-)[A-Za-z0-9_-]{20,}/\1[redacted]/g
s/(xox[a-z]-|xapp-)[A-Za-z0-9-]{10,}/\1[redacted]/g
s/([sr]k_live_)[A-Za-z0-9]{16,}/\1[redacted]/g
s/(pypi-)[A-Za-z0-9_-]{50,}/\1[redacted]/g
# AWS key ids, Google, npm, Hugging Face.
s/(^|[^A-Za-z0-9]|\\[bfnrt]|\\u[0-9A-Fa-f]{4}|%[0-9A-Fa-f]{2}|\[[0-9;]*[mK])(A[KS]IA)[0-9A-Z]{16,}/\1\2[redacted]/g
s/(^|[^A-Za-z0-9]|\\[bfnrt]|\\u[0-9A-Fa-f]{4}|%[0-9A-Fa-f]{2}|\[[0-9;]*[mK])(AIza)[A-Za-z0-9_-]{35,}/\1\2[redacted]/g
s/(^|[^A-Za-z0-9]|\\[bfnrt]|\\u[0-9A-Fa-f]{4}|%[0-9A-Fa-f]{2}|\[[0-9;]*[mK])(npm_|hf_)[A-Za-z0-9]{30,}/\1\2[redacted]/g
# Anthropic, OpenAI, and other `sk-` API keys.
s/(^|[^A-Za-z0-9]|\\[bfnrt]|\\u[0-9A-Fa-f]{4}|%[0-9A-Fa-f]{2}|\[[0-9;]*[mK])(sk-(ant|proj|svcacct|admin|or)-)[A-Za-z0-9_-]{20,}/\1\2[redacted]/g
s/(^|[^A-Za-z0-9]|\\[bfnrt]|\\u[0-9A-Fa-f]{4}|%[0-9A-Fa-f]{2}|\[[0-9;]*[mK])(sk-)[A-Za-z0-9]{32,}/\1\2[redacted]/g
# Signed JSON Web Tokens.
s/(^|[^A-Za-z0-9]|\\[bfnrt]|\\u[0-9A-Fa-f]{4}|%[0-9A-Fa-f]{2}|\[[0-9;]*[mK])(eyJ)[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/\1\2[redacted]/g
# Private keys. A backslash counts only together with the letter it escapes: one
# taken alone could be the start of \" and would break the JSON. First a whole
# key on one line, with its line breaks escaped, whatever headers or diff and
# line-number columns it carries, or as one quoted string per line in source
# code. It stops at a control character, which separates the writer's fields.
# Then a key whose end is missing.
s#(-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----)(\\+[nrtu/]|\\\\n\\"(\\[nrt]|[ +])*\\"|-{0,4}[^"\\[:cntrl:]-])*-?(-----END )#\1[redacted]\5#g
s#(-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----)(\\+[nrt/]|[A-Za-z0-9+/= ])+#\1[redacted]#g
# The same on lines of its own.
/-----BEGIN [A-Z ]*PRIVATE KEY( BLOCK)?-----/,/-----END [A-Z ]*PRIVATE KEY( BLOCK)?-----/s#^[-+ ]?[A-Za-z0-9+/=]{16,}$#[redacted]#
