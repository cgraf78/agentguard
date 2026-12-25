# shell-pipelines.awk — list the pipelines of a shell command, one per line.
#
# The command classifier splits a command into fragments and drops what joined
# them. guard-credential-print.sh needs to know what a command's output is
# piped into, so this prints every pipeline with its stages in order:
#
#   <captured><RS><stage><RS><stage>...
#
# <captured> is 1 inside $(...) or backticks whose result is not printed again
# by an echo or printf, else 0. A stage is a list of <US>-ended items:
#
#   w<word>    a word, unquoted, without anything the shell would expand
#   v<word>    the same, with an expansion left in it as written
#              (in both, <FS> is a dollar sign that is plain text, and \002 a
#              line break, which separates commands in the script of a shell)
#   I<target>  input redirected from <target>
#   O<target>  standard output redirected to <target>
#
# The last line is a lone dot.
#
# Output leaves a group such as `{ a; b; } | c` or a loop through what follows
# the group, so `a` is printed as the pipeline `a | c`. Heredoc bodies and
# comments are skipped. A group that reads a pipe, such as `a | while read x`,
# is the stage `(group)`. What runs in a subshell stands between a pipeline whose
# first stage is the lone word `(` and one with `)`, since a `cd` or `unset` in
# there ends with it. This is a reader for ordinary commands and not a full
# parser: on odd syntax it may miss a pipeline, never fail.
#
# Run in the C locale with the command on standard input.

BEGIN {
  RS_ = "\036"; US = "\037"; DOLLAR = "\034"
  opener["{"] = opener["if"] = opener["while"] = opener["until"] = 1
  opener["for"] = opener["select"] = opener["case"] = 1
  closer["}"] = closer["fi"] = closer["done"] = closer["esac"] = 1
  joiner["then"] = joiner["else"] = joiner["elif"] = joiner["do"] = joiner["!"] = 1
}

{ text = text (NR > 1 ? "\n" : "") $0 }

# Levels: every group and substitution opens one. Each holds the finished
# pipelines of its body (body[l]) until the text after it is known.
function open_level(t) {
  # What a loop or subshell does with its input is not followed.
  if (t != "$" && t != "`" && t != "a" && t != "<" && stages[level] != "") {
    stages[level] = stages[level] "w(group)" US RS_
  }
  level++
  after[level] = 0
  type[level] = t
  body[level] = inner[level] = stages[level] = stage[level] = ""
  reset_word()
  started[level] = quoted[level] = 0
}

function reset_word() { word[level] = ""; has[level] = var[level] = 0; redirect[level] = "" }

function end_word(   w, r) {
  if (!has[level]) return
  w = word[level]; r = redirect[level]
  gsub(/[\002\035\036\037]/, " ", w)
  gsub(/\n/, "\002", w)
  if (r != "") {
    if (r != "-") stage[level] = stage[level] r w US
  } else if (!started[level] && !var[level] && !quoted[level] && (w in joiner)) {
    # The next word is in command position too.
  } else if (!started[level] && !quoted[level] && (w in opener)) {
    reset_word()
    open_level(w)
    # The words of `for x in a b` and `case x in` are not a command.
    if (w == "for" || w == "select" || w == "case") { stage[level] = "w" w US; started[level] = 1 }
    return
  } else if (!started[level] && !quoted[level] && (w in closer)) {
    has[level] = 0
    end_pipeline()
    if (level > 1 && type[level] != "(" && type[level] != "<" && type[level] != "a" && type[level] != "$" && type[level] != "`") close_level()
    return
  } else {
    stage[level] = stage[level] (var[level] ? "v" : "w") w US
    started[level] = 1
  }
  reset_word()
  quoted[level] = 0
}

function end_stage() {
  end_word()
  stages[level] = stages[level] stage[level] RS_
  stage[level] = ""
  started[level] = after[level] = 0
}

# Finish the pipeline: itself, and each one that ran in a group whose output
# it passes on.
function end_pipeline(   n, i, held, part) {
  end_word()
  if (stage[level] == "" && stages[level] == "" && inner[level] == "") return
  end_stage()
  n = split(inner[level], held, "\n")
  for (i = 1; i <= n; i++) {
    if (split(held[i], part, "\035") == 2) {
      body[level] = body[level] part[2] substr(stages[level], part[1] + 1) "\n"
    }
  }
  if (stages[level] != RS_) body[level] = body[level] "0" RS_ stages[level] "\n"
  stages[level] = inner[level] = ""
}

# A group's pipelines continue in the enclosing pipeline. A substitution's do
# so only where the enclosing command prints its arguments or reads them as
# files; otherwise its output is captured.
function close_level(   t, b, n, i, line) {
  end_pipeline()
  t = type[level]; b = body[level]
  level--
  if (b != "" && t ~ /^[($`<]$/) b = "0" RS_ "w(" US RS_ "\n" b "0" RS_ "w)" US RS_ "\n"
  if (t == "$" || t == "`") {
    if (stage[level] !~ /^[wv]([^\037]*\/)?(echo|printf|print)\037/) {
      gsub(/(^|\n)0/, "&\001", b); gsub(/0\001/, "1", b)
    }
    has[level] = var[level] = 1
    word[level] = word[level] (t == "`" ? "``" : "$()")
  } else if (t == "a") {
    b = ""
  } else if (t != "<") {
    after[level] = 1
  }
  if (b ~ /^1/) { out = out b; return }
  # Only stages from here on read the group's output, so note where that is.
  n = split(b, line, "\n")
  for (i = 1; i <= n; i++) {
    if (line[i] != "") inner[level] = inner[level] length(stages[level]) "\035" line[i] "\n"
  }
}

function skip_blanks() { while (c[i + 1] == " " || c[i + 1] == "\t") i++ }

function add_heredoc(strip,   d, ch) {
  skip_blanks()
  d = ""
  while (i < n) {
    ch = c[i + 1]
    if (ch ~ /[ \t\n;|&<>()]/) break
    if (ch !~ /['"\\]/) d = d ch
    i++
  }
  delims++
  delim[delims] = d; strips[delims] = strip
}

# At a line end with heredocs pending: move past their bodies.
function skip_heredocs(   k, line, part) {
  for (k = 1; k <= delims; k++) {
    while (i < n) {
      line = part = ""
      while (i < n && c[i + 1] != "\n") {
        part = part c[++i]
        if (length(part) == 256) { line = line part; part = "" }
      }
      line = line part
      if (i < n) i++
      if (strips[k]) sub(/^\t+/, "", line)
      if (line == delim[k]) break
    }
  }
  delims = 0
}

function add_plain(ch) { add_char(ch == "$" ? DOLLAR : ch) }
function add_char(ch) { word[level] = word[level] ch; has[level] = 1 }

# Add ch and the characters after it that are plain here too, 256 at most. Some
# awks copy the whole word for each addition: 256 KB took them half a minute.
function add_run(ch,   k, x) {
  for (k = 1; k < 256 && i < n; k++) {
    x = c[i + 1]
    # The slash apart: BusyBox takes the backslash of `[\/]` for a plain one.
    if (q == "" ? x !~ /^[A-Za-z0-9_.,:=+@%-]$/ && x != "/" : x ~ /^['"\\$`]$/) break
    ch = ch x
    i++
  }
  add_char(ch)
}

function set_redirect(kind) {
  # A number right before the operator names the descriptor.
  fd = ""
  if (has[level] && !quoted[level] && word[level] ~ /^[0-9]$/) { fd = word[level]; has[level] = 0; word[level] = "" }
  end_word()
  if (kind == "O" && fd != "" && fd != "1") kind = "-"
  if (kind == "I" && fd != "" && fd != "0") kind = "-"
  redirect[level] = kind
}

END {
  gsub(/\034/, " ", text)
  n = split(text, c, "")
  level = 0
  open_level("")
  q = ""
  for (i = 1; i <= n; i++) {
    ch = c[i]; nx = c[i + 1]

    if (q == "'") {
      if (ch == "'") q = ""
      else if (ansi && ch == "\\") { i++; add_char(ch nx) }
      else if (ch == "$") add_plain(ch)
      else add_run(ch)
      continue
    }
    if (ch == "\\") {
      if (nx == "\n") { i++; continue }
      if (q == "\"" && nx !~ /[$`"\\]/) { add_char(ch); continue }
      i++; add_plain(nx)
      continue
    }
    if (ch == "\"") {
      q = (q == "\"" ? "" : "\"")
      has[level] = quoted[level] = 1
      continue
    }
    if (ch == "$") {
      if (nx == "(") {
        if (c[i + 2] == "(") {
          # Arithmetic.
          for (i += 3; i <= n && !(c[i] == ")" && c[i + 1] == ")"); i++);
          i++; add_char("$(())"); var[level] = 1
          continue
        }
        i++; saved[level] = q; q = ""
        open_level("$")
        continue
      }
      if (nx == "{") {
        depth = 0
        do {
          if (c[i] == "{") depth++
          if (c[i] == "}") depth--
          add_char(c[i]); i++
        } while (i <= n && (depth > 0 || c[i - 1] == "$"))
        i--; var[level] = 1
        continue
      }
      if (nx == "'" && q == "") { ansi = 1; q = "'"; i++; has[level] = quoted[level] = 1; continue }
      add_char(ch)
      if (nx ~ /[A-Za-z0-9_@*#?!$-]/) var[level] = 1
      continue
    }
    if (ch == "`") {
      if (type[level] == "`" && q == "") { close_level(); q = saved[level]; continue }
      saved[level] = q; q = ""
      open_level("`")
      continue
    }
    if (q == "\"") { add_run(ch); continue }

    if (ch == "'") { ansi = 0; q = "'"; has[level] = quoted[level] = 1; continue }
    if (ch == " " || ch == "\t") { end_word(); continue }
    if (ch == "#" && !has[level]) {
      while (i < n && c[i + 1] != "\n") i++
      continue
    }
    if (ch == "\n") {
      end_pipeline()
      if (delims) skip_heredocs()
      continue
    }
    if (ch == ";") { end_pipeline(); continue }
    if (ch == "&") {
      if (nx == ">") {
        i++; if (c[i + 1] == ">") i++
        end_word(); redirect[level] = "O"; skip_blanks()
        continue
      }
      end_pipeline()
      continue
    }
    if (ch == "|") {
      if (nx == "|") { i++; end_pipeline(); continue }
      if (nx == "&") i++
      end_word()
      # A line may end after the `|`.
      while (c[i + 1] ~ /^[ \t\n]$/) i++
      end_stage()
      continue
    }
    if (ch == "<" || ch == ">") {
      if (nx == "(") {
        # `cat <(cmd)` prints what cmd prints; so treat it as a group.
        # A loop's `done < <(cmd)` reads it like a pipe instead.
        end_word(); i++; saved[level] = q; redirect[level] = ""
        open_level(after[level] ? "a" : "<")
        continue
      }
      if (ch == "<" && nx == "<") {
        if (c[i + 2] == "<") { i += 2; set_redirect("-"); skip_blanks(); continue }
        end_word(); i++
        strip = (c[i + 1] == "-")
        if (strip) i++
        add_heredoc(strip)
        continue
      }
      if (ch == ">" && nx == "&") {
        # `>&2` still shows the text and `2>&1` changes nothing here.
        i++; set_redirect("-"); skip_blanks()
        continue
      }
      set_redirect(ch == "<" ? "I" : "O")
      if (nx == ">" || nx == "|" || nx == "&") i++
      skip_blanks()
      continue
    }
    if (ch == "(") {
      if (nx == "(" && !has[level] && !started[level]) {
        for (i += 2; i <= n && !(c[i] == ")" && c[i + 1] == ")"); i++);
        i++
        continue
      }
      if (nx == ")") {
        # `name()` starts a function and runs nothing.
        i++; reset_word(); stage[level] = ""; started[level] = 0
        continue
      }
      if (has[level] && word[level] ~ /=$/) { open_level("a"); continue }
      if (type[level] == "case" && !has[level] && !started[level]) continue
      end_word(); saved[level] = q
      open_level("(")
      continue
    }
    if (ch == ")") {
      end_word()
      # The end of a pattern in `case`.
      if (type[level] == "case") { stage[level] = stages[level] = ""; started[level] = 0; continue }
      while (level > 1 && type[level] !~ /^[($<a]$/) close_level()
      if (level > 1) { close_level(); q = saved[level] }
      continue
    }
    add_run(ch)
  }
  while (level > 1) close_level()
  end_pipeline()
  printf "%s%s", out, body[1]
  # The reader has to know that nothing is missing, the input included.
  if (NR) print "."
}
