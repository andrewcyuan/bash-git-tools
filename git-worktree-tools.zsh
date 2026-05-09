# Git Worktree helpers/functions

# Convention:
#   main              -> ../-main
#   feature/login    -> ../-feature-login

__gwt_usage() {
  cat <<'EOF'
Usage:
  gwt [-b] [branch]    Add a worktree. With no branch, select one with fzf.
  gwtcd [branch]       cd into a worktree. With no branch, select one with fzf.
  gwtcd -i             Deprecated; same as gwtcd with no arguments.
  gwtrm [-f] [branch]  Remove a worktree. With no branch, select one with fzf.
  gwtls               List worktrees.
  gwtprune            Prune stale worktree metadata.
EOF
}

__gwt_require_git_repo() {
  if ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "Error: not inside a git repository"
    return 1
  fi
}

__gwt_require_fzf() {
  if ! command -v fzf >/dev/null 2>&1; then
    echo "Error: fzf is required for interactive selection"
    return 1
  fi
}

__gwt_dir_for_branch() {
  local branch="$1"
  local safe_branch="${branch//\//-}"

  printf '../-%s\n' "$safe_branch"
}

__gwt_realpath_existing() {
  local _path="$1"

  if [ -z "$_path" ]; then
    return 1
  fi

  (
    cd "$_path" 2>/dev/null && pwd -P
  )
}

__gwt_realpath_maybe_missing() {
  local _path="$1"
  local parent
  local base

  if [ -z "$_path" ]; then
    return 1
  fi

  parent="$(dirname "$_path")"
  base="$(basename "$_path")"

  parent="$(__gwt_realpath_existing "$parent")" || return 1

  printf '%s/%s\n' "$parent" "$base"
}

__gwt_worktree_paths() {
  git worktree list --porcelain |
    awk '/^worktree / { sub(/^worktree /, ""); print }'
}

__gwt_is_registered_worktree_path() {
  local _path="$1"
  local normalized_path
  local wt
  local normalized_wt

  normalized_path="$(__gwt_realpath_existing "$_path")" || return 1

  while IFS= read -r wt; do
    normalized_wt="$(__gwt_realpath_existing "$wt")" || continue

    if [ "$normalized_wt" = "$normalized_path" ]; then
      return 0
    fi
  done < <(__gwt_worktree_paths)

  return 1
}

__gwt_branch_for_worktree_path() {
  local _path="$1"

  git worktree list --porcelain |
    awk -v target="$_path" '
      $1 == "worktree" {
        current = substr($0, 10)
      }

      $1 == "branch" && current == target {
        branch = substr($0, 8)
        sub(/^refs\/heads\//, "", branch)
        print branch
      }
    '
}

__gwt_select_branch() {
  __gwt_require_fzf || return 1

  git branch --all --format='%(refname:short)' |
    sed 's#^remotes/origin/##' |
    grep -v '^origin/HEAD$' |
    grep -v '^HEAD$' |
    sort -u |
    fzf --prompt="Select branch: "
}

__gwt_select_worktree_path() {
  __gwt_require_fzf || return 1

  local selected

  selected="$(
    git worktree list --porcelain |
      awk '
        $1 == "worktree" {
          path = substr($0, 10)
          branch = ""
        }

        $1 == "branch" {
          branch = substr($0, 8)
          sub(/^refs\/heads\//, "", branch)
        }

        /^$/ {
          if (path != "") {
            if (branch != "") {
              printf "%s\t%s\n", branch, path
            } else {
              printf "%s\t%s\n", "(detached)", path
            }
          }
          path = ""
          branch = ""
        }

        END {
          if (path != "") {
            if (branch != "") {
              printf "%s\t%s\n", branch, path
            } else {
              printf "%s\t%s\n", "(detached)", path
            }
          }
        }
      ' |
      fzf --prompt="Select worktree: " --with-nth=1,2
  )"

  if [ -z "$selected" ]; then
    return 1
  fi

  printf '%s\n' "$selected" | awk -F '\t' '{ print $2 }'
}

gwt() {
  local OPTIND=1
  local newbranch=false
  local opt

  while getopts "bh" opt; do
    case "$opt" in
      b) newbranch=true ;;
      h) __gwt_usage; return 0 ;;
      *) echo "Usage: gwt [-b] [branch]"; return 1 ;;
    esac
  done

  shift $((OPTIND - 1))

  __gwt_require_git_repo || return 1

  local branch="$1"

  if [ -z "$branch" ]; then
    if [ "$newbranch" = "true" ]; then
      echo "Usage: gwt -b <new-branch>"
      return 1
    fi

    branch="$(__gwt_select_branch)" || return 1
  fi

  if [ -z "$branch" ]; then
    echo "No branch selected"
    return 1
  fi

  local dir
  local dir_display
  dir_display="$(__gwt_dir_for_branch "$branch")"
  dir="$(__gwt_realpath_maybe_missing "$dir_display")" || {
    echo "Error: could not resolve target path: $dir_display"
    return 1
  }

  if [ -e "$dir" ]; then
    echo "Error: target path already exists: $dir"
    return 1
  fi

  if [ "$newbranch" = "true" ]; then
    git worktree add -b "$branch" "$dir" || return 1
  else
    git worktree add "$dir" "$branch" || return 1
  fi

  if [ -f .env ]; then
    if [ -e "$dir/.env" ]; then
      echo "Skipping .env copy because $dir/.env already exists"
    else
      cp .env "$dir/.env" || {
        echo "Warning: worktree created, but failed to copy .env"
        return 1
      }
    fi
  fi
}

gwtrm() {
  local OPTIND=1
  local force=false
  local opt

  while getopts "fh" opt; do
    case "$opt" in
      f) force=true ;;
      h) __gwt_usage; return 0 ;;
      *) echo "Usage: gwtrm [-f] [branch]"; return 1 ;;
    esac
  done

  shift $((OPTIND - 1))

  __gwt_require_git_repo || return 1

  local input="$1"
  local dir
  local dir_display

  if [ -z "$input" ]; then
    dir="$(__gwt_select_worktree_path)" || return 1
    dir_display="$dir"
  else
    dir_display="$(__gwt_dir_for_branch "$input")"
    dir="$(__gwt_realpath_existing "$dir_display")" || {
      echo "Error: worktree directory does not exist: $dir_display"
      return 1
    }
  fi

  if ! __gwt_is_registered_worktree_path "$dir"; then
    echo "Error: not a registered worktree: $dir_display"
    echo "Resolved path: $dir"
    echo "Run: git worktree list"
    return 1
  fi

  if [ "$force" = "true" ]; then
    git worktree remove --force "$dir"
  else
    git worktree remove "$dir"
  fi
}

gwtcd() {
  local OPTIND=1
  local deprecated_interactive=false
  local opt

  while getopts "ih" opt; do
    case "$opt" in
      i) deprecated_interactive=true ;;
      h) __gwt_usage; return 0 ;;
      *) echo "Usage: gwtcd [branch]"; return 1 ;;
    esac
  done

  shift $((OPTIND - 1))

  __gwt_require_git_repo || return 1

  if [ "$deprecated_interactive" = "true" ]; then
    echo "Note: gwtcd -i is deprecated; use gwtcd with no arguments instead."
  fi

  local input="$1"
  local dir
  local dir_display

  if [ -z "$input" ]; then
    dir="$(__gwt_select_worktree_path)" || return 1
  else
    dir_display="$(__gwt_dir_for_branch "$input")"
    dir="$(__gwt_realpath_existing "$dir_display")" || {
      echo "Error: worktree directory does not exist: $dir_display"
      return 1
    }
  fi

  if [ ! -d "$dir" ]; then
    echo "Error: worktree directory does not exist: $dir"
    return 1
  fi

  cd "$dir" || return 1
}

alias gwtprune='git worktree prune'
alias gwtls='git worktree list'
