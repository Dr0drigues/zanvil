[[ "${ZANVIL_MODULE_KUBE:-}" != "true" ]] && return 0

# ==============================================================================
# Garde-fou kubectl sur les contextes proteges
# ==============================================================================
# Une commande qui modifie le cluster (apply, delete, scale, drain, edit, patch, rollout
# restart|undo...) sur un contexte protege demande de retaper le nom du contexte (ou son
# alias de ~/.kube/.context_aliases) avant de partir. Lecture seule et --dry-run passent.
#
# ZANVIL_KUBE_PROTECTED : motif zsh des contextes proteges (defaut *prod*|*prd*),
#   vide pour desactiver. Sans terminal pour repondre, la commande est refusee.
# Sortie coloree par kubecolor s'il est installe et que la sortie est un terminal.
# Le garde ne couvre que l'appel interactif `kubectl` : un script lance `command kubectl`.

# Terminal ou lire la confirmation ; surchargeable par les tests seulement.
_KUBE_GUARD_TTY="${_KUBE_GUARD_TTY:-/dev/tty}"

# Usage : _kube_guard_needed <args kubectl...> ; code 0 si la commande modifie le cluster
_kube_guard_needed() {
    local -a words=("$@")
    # The verb is the first word that is a kubectl verb: a global flag taking a value
    # (-v 6, --as admin, --request-timeout 5s) must not turn its value into the verb.
    local verb="" sub="" a i
    for (( i = 1; i <= $#words; i++ )); do
        a=${words[i]}
        case "$a" in
            --context|--namespace|-n|--kubeconfig|--cluster|--user|-s|--server) (( i++ )) ;;
            -*) ;;
            *)
                if [[ -n "$verb" ]]; then
                    sub=$a; break
                fi
                [[ "$a" == (apply|create|delete|edit|patch|replace|scale|drain|cordon|uncordon|taint|set|annotate|label|autoscale|rollout|run|exec|debug|expose|cp|attach|certificate|get|describe|logs|explain|top|version|config|cluster-info|auth|wait|diff|events|port-forward|proxy|api-resources|api-versions|completion|plugin|kustomize|options|alpha) ]] && verb=$a
                ;;
        esac
    done
    # Only a real dry-run is safe: --dry-run=none sends the change.
    (( ${words[(I)--dry-run|--dry-run=client|--dry-run=server]} )) && return 1
    case "$verb" in
        apply|create|delete|edit|patch|replace|scale|drain|cordon|uncordon|taint|set|annotate|label|autoscale) return 0 ;;
        run|exec|debug|expose|cp|attach) return 0 ;;
        rollout) [[ "$sub" == (restart|undo|pause|resume) ]] ;;
        certificate) [[ "$sub" == (approve|deny) ]] ;;
        *) return 1 ;;
    esac
}

# Contexte vise : --context explicite, sinon le contexte courant (un seul fork, et seulement
# pour une commande qui modifie). --kubeconfig is passed on, so the current context is read
# from the file the command will use.
_kube_guard_context() {
    local a prev="" ctx=""
    local -a kc=()
    for a in "$@"; do
        [[ "$prev" == --context ]] && ctx=$a
        [[ "$a" == --context=* ]] && ctx=${a#--context=}
        [[ "$prev" == --kubeconfig ]] && kc=(--kubeconfig "$a")
        [[ "$a" == --kubeconfig=* ]] && kc=(--kubeconfig "${a#--kubeconfig=}")
        prev=$a
    done
    [[ -n "$ctx" ]] && { print -r -- "$ctx"; return; }
    command kubectl config current-context "${kc[@]}" 2>/dev/null
}

# Usage : _kube_guard_protected <context> ; code 0 si le contexte est protege
_kube_guard_protected() {
    local pattern="${ZANVIL_KUBE_PROTECTED-*prod*|*prd*}"
    [[ -n "$pattern" && -n "$1" && "$1" == ${~pattern} ]]
}

# Usage : _kube_guard_confirm <context> <commande affichee> ; code 0 si le nom est retape
_kube_guard_confirm() {
    local ctx="$1" alias_name="" line answer
    # Alias court accepte en plus du nom complet
    if [[ -r "$HOME/.kube/.context_aliases" ]]; then
        for line in "${(@f)$(<"$HOME/.kube/.context_aliases")}"; do
            [[ "${line#*=}" == "$ctx" ]] && { alias_name=${line%%=*}; break; }
        done
    fi
    if ! { true <"$_KUBE_GUARD_TTY"; } 2>/dev/null; then
        _ui_msg_fail "Contexte protege ($ctx) et aucun terminal pour confirmer : refuse." >&2
        return 1
    fi
    _ui_msg_warn "Contexte protege : $ctx" >&2
    printf "Retapez le nom du contexte%s pour confirmer « %s » : " \
        "${alias_name:+ (ou $alias_name)}" "$2" >&2
    read -r answer <"$_KUBE_GUARD_TTY"
    if [[ -z "$answer" || ( "$answer" != "$ctx" && "$answer" != "$alias_name" ) ]]; then
        _ui_msg_info "Annule" >&2
        return 1
    fi
}

kubectl() {
    if [[ -n "${ZANVIL_KUBE_PROTECTED-*prod*|*prd*}" ]] && _kube_guard_needed "$@"; then
        local ctx
        ctx=$(_kube_guard_context "$@")
        if _kube_guard_protected "$ctx"; then
            _kube_guard_confirm "$ctx" "kubectl $*" || return 1
        fi
    fi
    if [[ -t 1 ]] && (( $+commands[kubecolor] )); then
        command kubecolor "$@"
    else
        command kubectl "$@"
    fi
}
