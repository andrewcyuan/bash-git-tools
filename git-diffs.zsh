### GIT DIFFS ###
dif() {
  if [[ $# -gt 1 ]]; then
    echo "Maximum one argument for diff location; ex. HEAD~1"
  elif [[ $# -eq 1 ]]; then
    git diff "$1" | delta --navigate --side-by-side
  else
    git diff | delta --navigate --side-by-side
  fi
}

difs() {
  if [[ $# -gt 1 ]]; then
    echo "Maximum one argument for diff location; ex. HEAD~1"
  elif [[ $# -eq 1 ]]; then
    git diff "$1" --staged | delta --navigate --side-by-side
  else
    git diff --staged | delta --navigate --side-by-side
  fi
}


### GIT PR REVIEW ###
gpr_basic() {
  if [ "$#" -eq 0 ]; then
    echo "You must provide an argument for the base branch!"
    return 1
  fi

  local base="$1"
  shift

  local with_staged=0
  local with_local=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --staged) with_staged=1 ;;
      --local)  with_local=1 ;;
      *)
        echo "Unknown flag: $1"
        return 1
        ;;
    esac
    shift
  done

  local merge_base
  merge_base="$(git merge-base "$base" HEAD)" || return 1

  if [ "$with_local" -eq 1 ]; then
    # merge-base -> working tree, includes committed PR changes + staged + unstaged
    git diff "$merge_base" | delta --navigate --side-by-side
  elif [ "$with_staged" -eq 1 ]; then
    # merge-base -> index, includes committed PR changes + staged only
    git diff --cached "$merge_base" | delta --navigate --side-by-side
  else
    # merge-base -> HEAD, normal PR diff
    git diff "$merge_base" HEAD | delta --navigate --side-by-side
  fi
}
