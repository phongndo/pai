# Load once with eval "$(pai --shell zsh)". Each invocation owns its socket.
if zmodload -F zsh/net/socket b:zsocket && zmodload -F zsh/stat b:zstat &&
   zmodload -F zsh/system b:syswrite b:sysread; then
  function pai {
    emulate -L zsh
    unsetopt multibyte
    if [[ -n $PAI_HOOK ]]; then command pai "$@"; return; fi
    local verb=$1 REPLY
    [[ $verb == --json ]] && verb=$2
    case $verb in
      send|wait|read|stop|ls|--version) ;;
      *) command pai "$@"; return ;;
    esac
    if [[ ${@[(Ie)--help]} != 0 || ${@[(Ie)-h]} != 0 ]]; then command pai "$@"; return; fi
    # Host-qualified selectors need the executable. Ordinary message
    # text (including paths and slash commands) stays on the fast path.
    local target=$2
    [[ $1 == --json ]] && target=$3
    if [[ $target == --host || $target == */* || ( $verb == (ls|wait|read) && $* == */* ) ]]; then
      command pai "$@"; return
    fi
    # Negotiate new read-only modes through the versioned executable.
    # P5 has no way to distinguish an unavailable option from bad input.
    if [[ $verb == (ls|wait|read) && (
          ${@[(Ie)--group]} != 0 || ${@[(Ie)--checkpoint]} != 0 ||
          ${@[(Ie)--all]} != 0 || ${@[(Ie)--ready]} != 0 ||
          ${@[(Ie)--brief]} != 0 || ${@[(Ie)--field]} != 0 ||
          ( $verb == read && ${@[(Ie)--grep]} != 0 && $target == *:* ) ||
          ( $verb == read && ${@[(Ie)--progress]} != 0 && ( $# -gt 4 || ( $# -gt 3 && $1 != --json ) ) )
        ) ]]; then
      command pai "$@"; return
    fi
    # Older daemons ignore explicit event limits on the shell protocol.
    if [[ $verb == read && ${@[(Ie)--events]} != 0 && ${@[(Ie)--limit]} != 0 ]]; then
      command pai "$@"; return
    fi
    # Launch, stdin and discovery need the calling process.
    if [[ $verb == send && ( ${@[(Ie)--resume]} != 0 || ${@[(Ie)--wake]} != 0 || ${@[(Ie)-]} != 0 ) ||
          $verb == ls && ( ${@[(Ie)--installed]} != 0 || ${@[(Ie)--harnesses]} != 0 ) ]]; then
      command pai "$@"; return
    fi
    local dir=${PAI_HOME:-$HOME/.pai}
    local -A st
    local -a fields=("${PWD:A}" "$PAI_SESSION" "$@")
    if [[ ${(j::)fields} == *$'\0'* ]]; then
      print -ru2 -- 'pai: NUL in argument'
      return 2
    fi
    local body="${(pj:\x00:)fields}"
    if [[ $dir != /* || $#dir -gt 93 || $#body -gt 262144 || $#fields -gt 145 ||
          ! $PWD -ef . ]] ||
       ! zstat -LH st -- "$dir" 2>/dev/null ||
       (( st[uid] != EUID || (st[mode] & 8#170077) != 8#40000 )) ||
       ! zsocket "$dir/pai.sock" 2>/dev/null; then
      command pai "$@"; return
    fi
    local fd=$REPLY piece reply
    {
      setopt localtraps
      trap '' PIPE
      if syswrite -o $fd "P5 $#body"$'\n'"$body"; then
        while sysread -i $fd -s 65536 piece; do reply+=$piece; done
        if [[ $reply[-3,-1] == $'\0'[0-6][oe] ]]; then
          if [[ $reply[-1] == e ]]; then
            syswrite -o 2 "$reply[1,-4]"
          else
            syswrite "$reply[1,-4]"
          fi
          return $reply[-2]
        fi
      fi
      # Delivery may already have committed. Never retry after writing.
      local cause=delivery_uncertain msg='lost reply, inspect history'
      if [[ $reply == '2{"error":'* ]]; then
        cause=daemon_incompatible
        msg='restart the older Pai daemon'
      elif [[ $verb == (read|wait|ls|--version) ]]; then
        cause=transport_error
      fi
      if [[ $1 == --json ]]; then
        printf '{"schema_version":1,"error":{"code":"%s","message":"%s","retryable":false}}\n' "$cause" "$msg"
      else
        print -ru2 -- "pai: $msg"
      fi
      return 1
    } always {
      exec {fd}>&-
    }
  }
fi
