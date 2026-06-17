declare -A people
people[and]="andrewcyuan"

prs () {
  if [ "$1" = "this" ]; then
    gh pr view --web
    return $?
  fi

  local author="${people[$1]}"
  shift

  local -a extra_args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      merged) extra_args+=(--state=merged) ;;
      open)   extra_args+=(--state=open) ;;
      hotfix) extra_args+=(--label=hotfix) ;;
      *)      echo "Unknown filter: $1" >&2; return 1 ;;
    esac
    shift
  done

  gh search prs "author:${author}" "${extra_args[@]}" --web
}

# Git PR review with inline GitHub review comments.
#
# Requirements: (install with brew on macos)
#   gh
#   jq
#   diffnav
#
# Usage:
#   gpr [base]
#   gpr main --staged
#   gpr main --local
#   gpr main --no-comments

# Absolute path to this file, captured at source time so watch mode can
# re-source it in a fresh shell to regenerate the annotated diff.
_GPR_SELF="${${(%):-%x}:A}"

_gpr_usage() {
  cat <<'EOF'
gpr — review a diff against a base branch in diffnav, with PR comments inline.

Usage:
  gpr <base> [--staged | --local] [--no-comments]

Range:
  (default)      merge-base..HEAD     committed changes
  --staged       merge-base..index    staged changes
  --local        merge-base..worktree uncommitted changes

Options:
  --no-comments  skip fetching GitHub PR review comments
  -h, --help     show this help

By default, open PR review comments are spliced inline near their lines.
diffnav auto-refreshes every 5s. Requires: gh, jq, diffnav.
EOF
}

_gpr_require() {
  local cmd="$1"

  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Missing required command: $cmd" >&2
    return 1
  fi
}

_gpr_diff() {
  local base="$1"
  local mode="$2"
  local context="$3"

  local merge_base
  merge_base="$(git merge-base "$base" HEAD)" || return 1

  local -a context_flag=()
  if [ -n "$context" ]; then
    context_flag=("-U$context")
  fi

  case "$mode" in
    committed)
      git diff "${context_flag[@]}" "$merge_base" HEAD
      ;;

    staged)
      git diff --cached "${context_flag[@]}" "$merge_base"
      ;;

    local)
      git diff "${context_flag[@]}" "$merge_base"
      ;;

    *)
      echo "Unknown diff mode: $mode" >&2
      return 1
      ;;
  esac
}

_gpr_fetch_review_comments() {
  local repo_full
  local owner
  local repo
  local pr_number

  repo_full="$(gh repo view --json nameWithOwner --jq '.nameWithOwner')" || return 1
  owner="${repo_full%%/*}"
  repo="${repo_full#*/}"

  pr_number="$(gh pr view --json number --jq '.number')" || return 1

  gh api graphql \
    -f owner="$owner" \
    -f repo="$repo" \
    -F number="$pr_number" \
    -f query='
      query($owner: String!, $repo: String!, $number: Int!) {
        repository(owner: $owner, name: $repo) {
          pullRequest(number: $number) {
            reviewThreads(first: 100) {
              nodes {
                isResolved
                diffSide
                line
                originalLine
                path
                comments(first: 100) {
                  nodes {
                    author {
                      login
                    }
                    body
                    outdated
                  }
                }
              }
            }
          }
        }
      }
    ' |
    jq -r '
      .data.repository.pullRequest.reviewThreads.nodes[]?
      | select(.path != null)
      | (.diffSide // "RIGHT") as $side
      | (.line // .originalLine) as $line
      | .path as $path
      | .isResolved as $resolved
      | select($line != null)
      | .comments.nodes[]?
      | (
          if $resolved then "resolved"
          elif .outdated then "outdated"
          else "active"
          end
        ) as $status
      | [
          $side,
          $path,
          ($line | tostring),
          (.author.login // "unknown"),
          (
            .body
            | gsub("\r"; " ")
            | gsub("\n"; " ")
            | gsub("\t"; " ")
          ),
          $status
        ]
      | @tsv
    '
}

_gpr_annotate() {
  local comments_file="$1"

  awk -v comments_file="$comments_file" '
    BEGIN {
      if (comments_file != "") {
        while ((getline row < comments_file) > 0) {
          if (row == "") continue

          n_parts = split(row, parts, "\t")
          if (n_parts < 6) continue

          side   = parts[1]
          file   = parts[2]
          line   = parts[3]
          author = parts[4]
          body   = parts[5]
          status = parts[6]

          gsub(/\\\\/, "\x01", body)
          gsub(/\\n/, "\n", body)
          gsub(/\\t/, "\t", body)
          gsub(/\\r/, "\r", body)
          gsub(/\x01/, "\\", body)

          key = side SUBSEP file SUBSEP line

          if (status == "active") {
            comment = "@" author ": " body
            if (key in comments_by_line) {
              comments_by_line[key] = comments_by_line[key] "\n" comment
            } else {
              comments_by_line[key] = comment
            }
          } else {
            _gpr_add_collapsed(key, status, author)
          }
        }
        close(comments_file)
      }
    }

    /^--- a\// {
      _gpr_flush_hunk()
      old_file = substr($0, 7)
      print
      next
    }

    /^\+\+\+ b\// {
      _gpr_flush_hunk()
      new_file = substr($0, 7)
      print
      next
    }

    /^@@ / {
      _gpr_flush_hunk()

      # Example:
      # @@ -10,6 +10,8 @@ optional context
      #
      # old side starts at 10
      # new side starts at 10

      in_hunk = 1
      hunk_header = $0
      hunk_len = 0
      old_extra = 0
      new_extra = 0

      old_part = hunk_header
      sub(/^@@ -/, "", old_part)
      sub(/[ ,].*$/, "", old_part)

      new_part = hunk_header
      sub(/^@@ -[^+]*\+/, "", new_part)
      sub(/[ ,].*$/, "", new_part)

      old_line = old_part - 1
      new_line = new_part - 1
      next
    }

    /^diff --git / {
      _gpr_flush_hunk()
      print
      next
    }

    {
      if (!in_hunk) {
        print
        next
      }

      _gpr_add_hunk_line($0)

      if ($0 ~ /^\+/ && $0 !~ /^\+\+\+/) {
        new_line++
        _gpr_add_comments("RIGHT", new_file, new_line)
        next
      }

      if ($0 ~ /^-/ && $0 !~ /^---/) {
        old_line++
        _gpr_add_comments("LEFT", old_file, old_line)
        next
      }

      if ($0 ~ /^ /) {
        old_line++
        new_line++
        _gpr_add_comments("RIGHT", new_file, new_line)
        _gpr_add_comments("LEFT", old_file, old_line)
        next
      }
    }

    END {
      _gpr_flush_hunk()
    }

    function _gpr_add_collapsed(key, status, author,    skey, authors, n, a, found, i) {
      skey = key SUBSEP status
      collapsed_count[skey]++

      authors = collapsed_authors[skey]
      if (authors == "") {
        collapsed_authors[skey] = author
        return
      }

      n = split(authors, a, ", ")
      found = 0
      for (i = 1; i <= n; i++) {
        if (a[i] == author) { found = 1; break }
      }
      if (!found) {
        collapsed_authors[skey] = authors ", " author
      }
    }

    function _gpr_collapsed_summary(key, status,    skey, n, authors) {
      skey = key SUBSEP status
      if (!(skey in collapsed_count)) return ""

      n = collapsed_count[skey]
      authors = collapsed_authors[skey]
      return n " " status " comment" (n > 1 ? "s" : "") " from " authors
    }

    function _gpr_add_hunk_line(line) {
      hunk_lines[++hunk_len] = line
    }

    function _gpr_add_annotation(side, text,    prefix) {
      gsub(/\r/, " ", text)
      gsub(/\n/, " ", text)
      gsub(/\t/, " ", text)

      if (side == "LEFT") {
        prefix = "-"
        old_extra++
      } else {
        prefix = "+"
        new_extra++
      }

      _gpr_add_hunk_line(prefix "# " text)
    }

    function _gpr_add_comments(side, file, line,    key, comments, count, parts, i, summary) {
      key = side SUBSEP file SUBSEP line

      if (key in comments_by_line) {
        comments = comments_by_line[key]
        count = split(comments, parts, "\n")

        for (i = 1; i <= count; i++) {
          _gpr_add_annotation(side, "REVIEW " parts[i])
        }
      }

      summary = _gpr_collapsed_summary(key, "resolved")
      if (summary != "") {
        _gpr_add_annotation(side, summary)
      }

      summary = _gpr_collapsed_summary(key, "outdated")
      if (summary != "") {
        _gpr_add_annotation(side, summary)
      }
    }

    function _gpr_adjusted_hunk_header(header,    old_spec, new_spec, suffix, new_start, new_count, old_start, old_count, parts) {
      old_spec = header
      sub(/^@@ -/, "", old_spec)
      sub(/ .*/, "", old_spec)

      new_spec = header
      sub(/^@@ -[^ ]* \+/, "", new_spec)
      sub(/ @@.*/, "", new_spec)

      suffix = header
      sub(/^@@ -[^ ]* \+[^ ]* @@/, "", suffix)

      split(old_spec, parts, ",")
      old_start = parts[1]
      old_count = (parts[2] == "" ? 1 : parts[2]) + old_extra

      split(new_spec, parts, ",")
      new_start = parts[1]
      new_count = (parts[2] == "" ? 1 : parts[2]) + new_extra

      return "@@ -" old_start "," old_count " +" new_start "," new_count " @@" suffix
    }

    function _gpr_flush_hunk(    i) {
      if (!in_hunk) return

      if (old_extra == 0 && new_extra == 0) {
        print hunk_header
      } else {
        print _gpr_adjusted_hunk_header(hunk_header)
      }

      for (i = 1; i <= hunk_len; i++) {
        print hunk_lines[i]
        delete hunk_lines[i]
      }

      in_hunk = 0
      hunk_header = ""
      hunk_len = 0
      old_extra = 0
      new_extra = 0
    }
  '
}

gpr() {
  case "$1" in
    -h|--help)
      _gpr_usage
      return 0
      ;;
  esac

  if [ "$#" -eq 0 ]; then
    _gpr_usage
    return 1
  fi

  local base="$1"
  shift

  local mode="committed"
  local fetch_comments=1

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --staged)
        mode="staged"
        ;;

      --local)
        mode="local"
        ;;

      --no-comments)
        fetch_comments=0
        ;;

      -h|--help)
        _gpr_usage
        return 0
        ;;

      *)
        echo "Unknown flag: $1" >&2
        _gpr_usage
        return 1
        ;;
    esac

    shift
  done

  setopt localoptions pipefail

  _gpr_require git || return 1
  _gpr_require diffnav || return 1

  local comments_file=""
  local fallback_reason=""
  local diff_context=""

  if [ "$fetch_comments" -eq 1 ]; then
    if ! command -v gh >/dev/null 2>&1; then
      fallback_reason="gh not installed"
    elif ! command -v jq >/dev/null 2>&1; then
      fallback_reason="jq not installed"
    elif ! gh pr view --json number --jq '.number' >/dev/null 2>&1; then
      fallback_reason="no PR found for current branch"
    else
      comments_file="$(mktemp /tmp/gpr-comments.XXXXXX)"
      trap "rm -f '$comments_file'" EXIT INT TERM
      _gpr_fetch_review_comments > "$comments_file" || true
      diff_context=20
    fi
  fi

  if [ -n "$fallback_reason" ]; then
    echo "# gpr: $fallback_reason — showing diff only" >&2
  fi

  # Watch mode re-runs a command rather than re-reading stdin, so rebuild the
  # full annotated pipeline as a self-contained command diffnav can re-execute.
  # The comments file is fetched once and stays static for the session.
  local inner="source ${(q)_GPR_SELF}; _gpr_diff ${(q)base} ${(q)mode} ${(q)diff_context} | _gpr_annotate ${(q)comments_file}"
  local watch_cmd="zsh -c ${(q)inner}"

  diffnav --side-by-side --watch --watch-interval 5s --watch-cmd "$watch_cmd"

  local rc=$?
  rm -f "$comments_file"
  trap - EXIT INT TERM
  return $rc
}
