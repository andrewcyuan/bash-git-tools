# Git PR review with inline GitHub review comments.
#
# Requirements: (install with brew on macos)
#   gh
#   jq
#   delta
#
# Usage:
#   gpr [base]
#   gpr main --with-staged
#   gpr main --with-local
#   gpr main --no-comments

_gpr_usage() {
  cat <<'EOF'
Usage:
  gpr <base-branch> [--with-staged] [--with-local] [--no-comments]

Examples:
  gpr main
  gpr main --with-staged
  gpr main --with-local
  gpr main --no-comments

Modes:
  default        Show merge-base -> HEAD
  --with-staged Show merge-base -> index
  --with-local  Show merge-base -> working tree

Comments:
  By default, gpr fetches GitHub PR review comments for the current branch's PR
  and displays them inline near matching line numbers.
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

  local merge_base
  merge_base="$(git merge-base "$base" HEAD)" || return 1

  case "$mode" in
    committed)
      # merge-base -> HEAD
      # Normal PR diff. Committed branch changes only.
      git diff "$merge_base" HEAD
      ;;

    staged)
      # merge-base -> index
      # Committed PR changes + staged local changes.
      git diff --cached "$merge_base"
      ;;

    local)
      # merge-base -> working tree
      # Committed PR changes + staged + unstaged local changes.
      git diff "$merge_base"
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

  awk -v comments_file="$comments_file" -v esc="$(printf '\033')" '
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
      old_file = substr($0, 7)
      print
      next
    }

    /^\+\+\+ b\// {
      new_file = substr($0, 7)
      print
      next
    }

    /^@@ / {
      # Example:
      # @@ -10,6 +10,8 @@ optional context
      #
      # old side starts at 10
      # new side starts at 10

      hunk = $0

      old_part = hunk
      sub(/^@@ -/, "", old_part)
      sub(/[ ,].*$/, "", old_part)

      new_part = hunk
      sub(/^@@ -[^+]*\+/, "", new_part)
      sub(/[ ,].*$/, "", new_part)

      old_line = old_part - 1
      new_line = new_part - 1

      print
      next
    }

    {
      print

      if ($0 ~ /^\+/ && $0 !~ /^\+\+\+/) {
        new_line++
        _gpr_print_comments("RIGHT", new_file, new_line)
        next
      }

      if ($0 ~ /^-/ && $0 !~ /^---/) {
        old_line++
        _gpr_print_comments("LEFT", old_file, old_line)
        next
      }

      if ($0 ~ /^ /) {
        old_line++
        new_line++
        _gpr_print_comments("RIGHT", new_file, new_line)
        _gpr_print_comments("LEFT", old_file, old_line)
        next
      }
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

    function _gpr_print_comments(side, file, line,    key, comments, count, parts, i, summary) {
      key = side SUBSEP file SUBSEP line

      if (key in comments_by_line) {
        comments = comments_by_line[key]
        count = split(comments, parts, "\n")

        for (i = 1; i <= count; i++) {
          print " " esc "[1;35m\xe2\x94\x82 REVIEW " parts[i] esc "[0m"
        }
      }

      summary = _gpr_collapsed_summary(key, "resolved")
      if (summary != "") {
        print " " esc "[2;37m\xe2\x94\x82 " summary esc "[0m"
      }

      summary = _gpr_collapsed_summary(key, "outdated")
      if (summary != "") {
        print " " esc "[2;37m\xe2\x94\x82 " summary esc "[0m"
      }
    }
  '
}

gpr() {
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
      --with-staged)
        mode="staged"
        ;;

      --with-local)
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
  _gpr_require delta || return 1

  local comments_file=""

  if [ "$fetch_comments" -eq 1 ]; then
    _gpr_require gh || return 1
    _gpr_require jq || return 1

    comments_file="$(mktemp /tmp/gpr-comments.XXXXXX)"
    trap "rm -f '$comments_file'" EXIT INT TERM

    _gpr_fetch_review_comments > "$comments_file" || true
  fi

  _gpr_diff "$base" "$mode" |
    _gpr_annotate "$comments_file" |
    delta --navigate --side-by-side --line-numbers --zero-style raw

  local rc=$?
  rm -f "$comments_file"
  trap - EXIT INT TERM
  return $rc
}
