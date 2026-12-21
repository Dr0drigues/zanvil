# ==============================================================================
# core/admin.zsh — Fonctions d'administration zanvil
# ==============================================================================
# Fonctions : zanvil-completions, zanvil-completion-add,
#             zanvil-completion-remove, zanvil-modules, zanvil-backup,
#             zanvil-restore, zanvil-config-reset
# Utilise les fonctions UI de ui.zsh (charge automatiquement avant ce fichier)
# ==============================================================================

# ==============================================================================
# Custom completions: completions.zsh ships the defaults (tracked), the user's
# additions and removals go to completions.local.zsh (ignored), sourced after it.
# Editing the tracked file made auto-update stop on "local modifications".
# ==============================================================================
_zanvil_completions_local_file() { print -r -- "$ZANVIL_DIR/completions.local.zsh"; }

# Effective "name:command" entries, one per line (shipped list, then local edits).
_zanvil_custom_completions() {
    (
        local _ZANVIL_CUSTOM_COMPLETIONS=()
        [[ -f "$ZANVIL_DIR/completions.zsh" ]] && source "$ZANVIL_DIR/completions.zsh"
        [[ -f "$ZANVIL_DIR/completions.local.zsh" ]] && source "$ZANVIL_DIR/completions.local.zsh"
        (( ${#_ZANVIL_CUSTOM_COMPLETIONS} )) && print -rl -- "${_ZANVIL_CUSTOM_COMPLETIONS[@]}"
    ) 2>/dev/null
}

# Drop the lines of completions.local.zsh that add or filter out <name>.
_zanvil_completions_local_drop() {
    local file=$(_zanvil_completions_local_file) name="$1"
    [[ -f "$file" ]] || return 0
    grep -vF -e "+=('$name:" -e ":#$name:*}" "$file" >| "$file.tmp"
    mv -f "$file.tmp" "$file"
}

# ==============================================================================
# zanvil-completion-add : Ajouter une completion personnalisee
# ==============================================================================
zanvil-completion-add() {
    local name="$1"
    local cmd="$2"

    if [[ -z "$name" ]] || [[ -z "$cmd" ]]; then
        echo -e "${_ui_bold}Usage:${_ui_nc} zanvil-completion-add <nom> <commande>"
        echo ""
        echo -e "${_ui_cyan}Exemples:${_ui_nc}"
        echo "  zanvil-completion-add bun \"bun completions\""
        echo "  zanvil-completion-add deno \"deno completions zsh\""
        echo "  zanvil-completion-add turbo \"turbo completion zsh\""
        echo ""
        echo -e "Les completions sont stockees dans: ${_ui_bold}~/.zanvil/completions.local.zsh${_ui_nc}"
        return 1
    fi
    if [[ ! "$name" =~ '^[A-Za-z0-9_.-]+$' ]]; then
        _ui_msg_fail "Invalid completion name: $name"
        return 1
    fi

    if _zanvil_custom_completions | grep -q "^$name:"; then
        echo -e "${_ui_yellow}[WARN]${_ui_nc} La completion '$name' existe deja."
        return 1
    fi

    # Dropping a local filter may bring a shipped entry back: append only if still missing.
    _zanvil_completions_local_drop "$name"
    if ! _zanvil_custom_completions | grep -q "^$name:"; then
        local entry="$name:$cmd"
        print -r -- "_ZANVIL_CUSTOM_COMPLETIONS+=(${(qq)entry})" >> "$(_zanvil_completions_local_file)"
    fi

    echo -e "${_ui_green}[OK]${_ui_nc} Completion '$name' ajoutee."
    echo -e "Lancez ${_ui_bold}zanvil-completions${_ui_nc} pour la charger."
}

# ==============================================================================
# zanvil-completion-remove : Supprimer une completion personnalisee
# ==============================================================================
zanvil-completion-remove() {
    local name="$1"

    if [[ -z "$name" ]]; then
        echo -e "${_ui_bold}Usage:${_ui_nc} zanvil-completion-remove <nom>"
        echo ""
        local available=
        available=$(_zanvil_custom_completions | sed 's/:.*//')
        if [[ -n "$available" ]]; then
            echo -e "${_ui_cyan}Completions installees:${_ui_nc}"
            echo "$available" | while read -r comp; do
                echo "  $comp"
            done
        fi
        return 1
    fi

    if [[ ! "$name" =~ '^[A-Za-z0-9_.-]+$' ]] || ! _zanvil_custom_completions | grep -q "^$name:"; then
        echo -e "${_ui_yellow}[WARN]${_ui_nc} La completion '$name' n'existe pas."
        return 1
    fi

    _zanvil_completions_local_drop "$name"
    # Still there: it comes from the shipped list, filter it out locally.
    if _zanvil_custom_completions | grep -q "^$name:"; then
        print -r -- "_ZANVIL_CUSTOM_COMPLETIONS=(\"\${(@)_ZANVIL_CUSTOM_COMPLETIONS:#$name:*}\")" \
            >> "$(_zanvil_completions_local_file)"
    fi

    echo -e "${_ui_green}[OK]${_ui_nc} Completion '$name' supprimee."
}

# ==============================================================================
# zanvil-completions : Charger les auto-completions
# ==============================================================================
zanvil-completions() {
    # Initialiser le système de completion AVANT de charger les completions
    autoload -Uz compinit && compinit -u -C

    _ui_header "Zanvil Completions"

    local loaded=0

    # Docker
    if command -v docker &> /dev/null; then
        if docker completion zsh &> /dev/null; then
            source <(docker completion zsh)
            echo -e "  ${_ui_green}✓${_ui_nc} Docker"
            ((loaded++))
        fi
    fi

    # kubectl
    if command -v kubectl &> /dev/null; then
        source <(kubectl completion zsh)
        echo -e "  ${_ui_green}✓${_ui_nc} Kubectl"
        ((loaded++))
    fi

    # helm
    if command -v helm &> /dev/null; then
        source <(helm completion zsh)
        echo -e "  ${_ui_green}✓${_ui_nc} Helm"
        ((loaded++))
    fi

    # gh (GitHub CLI)
    if command -v gh &> /dev/null; then
        source <(gh completion -s zsh)
        echo -e "  ${_ui_green}✓${_ui_nc} GitHub CLI"
        ((loaded++))
    fi

    # glab (GitLab CLI)
    if command -v glab &> /dev/null; then
        source <(glab completion -s zsh)
        echo -e "  ${_ui_green}✓${_ui_nc} GitLab CLI"
        ((loaded++))
    fi

    # terraform
    if command -v terraform &> /dev/null; then
        complete -o nospace -C terraform terraform
        echo -e "  ${_ui_green}✓${_ui_nc} Terraform"
        ((loaded++))
    fi

    # aws
    if command -v aws_completer &> /dev/null; then
        complete -C aws_completer aws
        echo -e "  ${_ui_green}✓${_ui_nc} AWS CLI"
        ((loaded++))
    fi

    # gcloud
    if [[ -f "$HOME/google-cloud-sdk/completion.zsh.inc" ]]; then
        source "$HOME/google-cloud-sdk/completion.zsh.inc"
        echo -e "  ${_ui_green}✓${_ui_nc} Google Cloud SDK"
        ((loaded++))
    fi

    # npm (eval au lieu de source pour éviter l'erreur _arguments)
    if command -v npm &> /dev/null; then
        eval "$(npm completion 2>/dev/null)" 2>/dev/null
        echo -e "  ${_ui_green}✓${_ui_nc} npm"
        ((loaded++))
    fi

    # pnpm
    if command -v pnpm &> /dev/null; then
        source <(pnpm completion zsh 2>/dev/null)
        echo -e "  ${_ui_green}✓${_ui_nc} pnpm"
        ((loaded++))
    fi

    # rustup & cargo
    if command -v rustup &> /dev/null; then
        { source <(rustup completions zsh 2>/dev/null); } 2>/dev/null
        { source <(rustup completions zsh cargo 2>/dev/null); } 2>/dev/null
        echo -e "  ${_ui_green}✓${_ui_nc} Rustup/Cargo"
        ((loaded++))
    fi

    # Completions personnalisées
    local -a custom_entries=("${(@f)$(_zanvil_custom_completions)}")
    custom_entries=("${(@)custom_entries:#}")
    if (( ${#custom_entries} )); then
        local custom_loaded=0 entry=
        for entry in "${custom_entries[@]}"; do
            # Ignorer les lignes vides ou commentées
            [[ -z "$entry" || "$entry" == \#* ]] && continue

            local name="${entry%%:*}"
            local cmd="${entry#*:}"

            if command -v "$name" &> /dev/null; then
                # Capture la sortie de la commande puis eval avec stderr supprimé
                local comp_script=""
                comp_script="$(${(z)cmd} 2>/dev/null)"
                if [[ -n "$comp_script" ]]; then
                    { eval "$comp_script"; } 2>/dev/null
                    echo -e "  ${_ui_green}✓${_ui_nc} $name ${_ui_cyan}(custom)${_ui_nc}"
                    ((loaded++))
                    ((custom_loaded++))
                else
                    echo -e "  ${_ui_red}✗${_ui_nc} $name ${_ui_yellow}(erreur)${_ui_nc}"
                fi
            fi
        done

        if [[ $custom_loaded -gt 0 ]]; then
            echo -e "\n  ${_ui_dim}$custom_loaded completion(s) personnalisee(s)${_ui_nc}"
        fi
    fi

    echo ""
    _ui_separator 44
    echo -e "${_ui_green}$loaded${_ui_nc} completions chargees"

}

# ==============================================================================
# zanvil-modules : Gestion des modules
# ==============================================================================
zanvil-modules() {
    if command -v zanvil &>/dev/null; then
        zanvil modules "$@"; return $?
    fi
    local zdir="${ZANVIL_DIR:-$HOME/.zanvil}"
    local config_file="$zdir/config.zsh"

    # Meme source que le CLI : les .module.toml (guard, description, default).
    local -A module_desc module_default
    local f g
    for f in "$zdir"/modules/*/.module.toml(N) "$zdir"/modules/*/*/.module.toml(N); do
        g=$(sed -nE 's/^guard *= *"ZANVIL_MODULE_([A-Z_]+)".*/\1/p' "$f")
        [[ -n "$g" ]] || continue
        module_desc[$g]=$(sed -nE 's/^description *= *"(.*)"/\1/p' "$f")
        module_default[$g]=$(sed -nE 's/^default *= *(true|false).*/\1/p' "$f")
    done
    # Guards sans module (integrations de rc.zsh)
    : ${module_desc[MISE]:=Gestionnaire de versions (Node, Java...)}
    : ${module_desc[NUSHELL]:=Integration Nushell (nush, nuc)}
    : ${module_default[MISE]:=true} ${module_default[NUSHELL]:=true}

    local action="${1:-list}"
    local module_name="${2:u}" # uppercase

    case "$action" in
        list|ls)
            _ui_header "Modules zanvil"
            printf "${_ui_bold}%-12s %-8s %s${_ui_nc}\n" "Module" "Statut" "Description"
            _ui_separator

            local mod var_name mod_state
            for mod in ${(ko)module_desc}; do
                var_name="ZANVIL_MODULE_${mod}"
                # Valeur chargee si definie, sinon la valeur par defaut du module.
                mod_state="${(P)var_name:-${module_default[$mod]:-false}}"
                if [[ "$mod_state" == "true" ]]; then
                    printf "  %-10s ${_ui_green}%-8s${_ui_nc} ${_ui_dim}%s${_ui_nc}\n" "$mod" "actif" "${module_desc[$mod]}"
                else
                    printf "  %-10s ${_ui_red}%-8s${_ui_nc} ${_ui_dim}%s${_ui_nc}\n" "$mod" "inactif" "${module_desc[$mod]}"
                fi
            done
            _ui_separator
            echo -e "  ${_ui_dim}Modifier: zanvil-modules enable|disable <module>${_ui_nc}"
            ;;

        enable|on|disable|off)
            local value=true
            [[ "$action" == (disable|off) ]] && value=false
            if [[ -z "$module_name" ]]; then
                _ui_msg_fail "Usage: zanvil-modules $action <module>"
                return 1
            fi
            if (( ! ${+module_desc[$module_name]} )); then
                _ui_msg_fail "Module inconnu: $module_name"
                _ui_msg_info "Modules disponibles: ${(oj:, :)${(k)module_desc}}"
                return 1
            fi
            if [[ ! -f "$config_file" ]]; then
                _ui_msg_fail "Fichier config introuvable: $config_file"
                return 1
            fi
            local key="ZANVIL_MODULE_${module_name}"
            # Ligne absente (module actif par defaut) : ajoutee, au lieu d'un sed qui ne
            # changeait rien en annoncant un succes.
            if grep -q "^${key}=" "$config_file"; then
                if [[ "$OSTYPE" == darwin* ]]; then
                    sed -i '' "s/^${key}=.*/${key}=${value}/" "$config_file"
                else
                    sed -i "s/^${key}=.*/${key}=${value}/" "$config_file"
                fi
            else
                print -r -- "${key}=${value}" >> "$config_file"
            fi
            if ! grep -qx "${key}=${value}" "$config_file"; then
                _ui_msg_fail "config.zsh non modifie ($key)"
                return 1
            fi
            if [[ "$value" == true ]]; then _ui_msg_ok "Module $module_name active"; else _ui_msg_ok "Module $module_name desactive"; fi
            _ui_msg_info "Rechargez avec: ss"
            ;;

        *)
            _ui_msg_fail "Action inconnue: $action"
            echo "Usage: zanvil-modules [list|enable|disable] [module]"
            return 1
            ;;
    esac
}

# ==============================================================================
# zanvil-backup / zanvil-restore : Sauvegarde et restauration
# ==============================================================================
zanvil-backup() {
    local backup_dir="${ZANVIL_DIR:-$HOME/.zanvil}/backups"
    local timestamp=$(date +%Y%m%d_%H%M%S)
    local dest="$backup_dir/$timestamp"

    mkdir -p "$dest"

    # Fichiers a sauvegarder
    local -a files=(
        "${ZANVIL_DIR:-$HOME/.zanvil}/config.zsh"
        "${ZANVIL_DIR:-$HOME/.zanvil}/completions.zsh"
        "${ZANVIL_DIR:-$HOME/.zanvil}/completions.local.zsh"
        "$HOME/.secrets"
        "$HOME/.gitlab_secrets"
    )

    _ui_header "Zanvil Backup"

    local count=0
    for f in "${files[@]}"; do
        if [[ -f "$f" ]]; then
            cp "$f" "$dest/"
            chmod 600 "$dest/$(basename "$f")"
            _ui_msg_ok "$(basename "$f")"
            ((count++))
        else
            echo -e "  ${_ui_dim}$(basename "$f") (absent)${_ui_nc}"
        fi
    done

    _ui_separator
    if [[ $count -gt 0 ]]; then
        _ui_msg_ok "$count fichier(s) sauvegarde(s) dans $dest"
    else
        _ui_msg_warn "Aucun fichier a sauvegarder"
        rmdir "$dest" 2>/dev/null
    fi
}

zanvil-restore() {
    local backup_dir="${ZANVIL_DIR:-$HOME/.zanvil}/backups"

    if [[ ! -d "$backup_dir" ]] || [[ -z "$(ls -A "$backup_dir" 2>/dev/null)" ]]; then
        _ui_msg_fail "Aucun backup disponible dans $backup_dir"
        return 1
    fi

    _ui_header "Zanvil Restore"

    local selected="$1"

    if [[ -z "$selected" ]]; then
        # Selection interactive
        local -a backups
        backups=($(ls -1r "$backup_dir"))

        if command -v fzf &>/dev/null; then
            selected=$(printf '%s\n' "${backups[@]}" | fzf --header="Choisir un backup" --prompt="Restore > ")
        else
            _ui_msg_info "Backups disponibles:"
            local i=1
            for b in "${backups[@]}"; do
                local file_count=$(ls -1 "$backup_dir/$b" 2>/dev/null | wc -l | tr -d ' ')
                printf "  ${_ui_bold}%d)${_ui_nc} %s ${_ui_dim}(%s fichiers)${_ui_nc}\n" $i "$b" "$file_count"
                ((i++))
            done
            echo ""
            echo -n "Numero: "
            read choice
            [[ "$choice" =~ ^[0-9]+$ ]] && selected="${backups[$choice]}"
        fi
    fi

    [[ -z "$selected" ]] && return 0

    local src="$backup_dir/$selected"
    if [[ ! -d "$src" ]]; then
        _ui_msg_fail "Backup introuvable: $selected"
        return 1
    fi

    _ui_msg_info "Restauration depuis $selected:"
    echo ""

    # Copy of what gets overwritten, listed by zanvil-restore like any backup.
    local pre="$backup_dir/pre-restore-$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$pre" && chmod 700 "$pre" || return 1

    for f in "$src"/*(ND); do
        local name="$(basename "$f")"
        local target=

        case "$name" in
            config.zsh|completions.zsh)
                target="${ZANVIL_DIR:-$HOME/.zanvil}/$name" ;;
            .secrets|.gitlab_secrets)
                target="$HOME/$name" ;;
            *)
                target="${ZANVIL_DIR:-$HOME/.zanvil}/$name" ;;
        esac

        if [[ -f "$target" ]]; then
            local diff_out=$(diff "$target" "$f" 2>/dev/null)
            if [[ -z "$diff_out" ]]; then
                echo -e "  ${_ui_dim}$name (identique)${_ui_nc}"
                continue
            fi
        fi

        if [[ -f "$target" ]]; then
            cp -p "$target" "$pre/$name" && chmod 600 "$pre/$name" || {
                _ui_msg_fail "Could not save $target, restore stopped"
                return 1
            }
        fi
        cp "$f" "$target"
        chmod 600 "$target"
        _ui_msg_ok "$name → $target"
    done

    _ui_separator
    rmdir "$pre" 2>/dev/null || \
        _ui_msg_info "Previous files saved in ${pre:t} (zanvil-restore ${pre:t} to undo)"
    _ui_msg_info "Rechargez avec: ss"
}

# ==============================================================================
# zanvil-config-reset : Restaurer la config par defaut
# ==============================================================================
zanvil-config-reset() {
    local config_file="${ZANVIL_DIR:-$HOME/.zanvil}/config.zsh"
    local default_file="${ZANVIL_DIR:-$HOME/.zanvil}/examples/config.zsh.example"

    if [[ ! -f "$default_file" ]]; then
        _ui_msg_fail "Template introuvable: $default_file"
        return 1
    fi

    if [[ ! -f "$config_file" ]]; then
        cp "$default_file" "$config_file"
        _ui_msg_ok "Config creee depuis le template"
        return 0
    fi

    # Afficher les differences
    local diff_output
    diff_output=$(diff "$config_file" "$default_file" 2>/dev/null)
    if [[ -z "$diff_output" ]]; then
        _ui_msg_ok "La config est deja aux valeurs par defaut"
        return 0
    fi

    _ui_msg_warn "Differences detectees:"
    echo "$diff_output"
    echo ""

    local response
    read -q "response?Restaurer aux valeurs par defaut ? [y/N] "
    echo ""
    if [[ "$response" != "y" ]]; then
        _ui_msg_info "Annule."
        return 0
    fi

    local timestamp=$(date +%Y%m%d_%H%M%S)
    cp "$config_file" "${config_file}.bak.${timestamp}"
    cp "$default_file" "$config_file"
    _ui_msg_ok "Config restauree (backup: config.zsh.bak.${timestamp})"
    _ui_msg_info "Rechargez avec: ss"
}

# ==============================================================================
# zanvil-switch : Switch rapide d'environnement
# ==============================================================================
# Combine kubeconfig + variables en un seul geste
# Profiles definis dans ~/.zanvil/profiles/*.zsh
zanvil-switch() {
    local profiles_dir="${ZANVIL_DIR:-$HOME/.zanvil}/profiles"
    local profile="$1"

    if [[ ! -d "$profiles_dir" ]]; then
        mkdir -p "$profiles_dir"
    fi

    # Sans argument : selection interactive
    if [[ -z "$profile" ]] || [[ "$profile" == "list" ]]; then
        _ui_header "Environnements"

        local -a profiles=()
        for f in "$profiles_dir"/*.zsh(N); do
            profiles+=($(basename "$f" .zsh))
        done

        if [[ ${#profiles[@]} -eq 0 ]]; then
            _ui_msg_info "Aucun profil configure dans $profiles_dir"
            echo ""
            echo -e "  ${_ui_dim}Creez un fichier .zsh dans profiles/ :"
            echo -e "  Exemple: profiles/app-dev.zsh${_ui_nc}"
            echo ""
            echo -e "  ${_ui_dim}Contenu type :${_ui_nc}"
            echo -e "  ${_ui_dim}  export KUBECONFIG=~/.kube/configs.d/app-dev.yml${_ui_nc}"
            echo -e "  ${_ui_dim}  kubectl config use-context app-dev${_ui_nc}"
            return 0
        fi

        if command -v fzf &>/dev/null; then
            profile=$(printf '%s\n' "${profiles[@]}" | fzf --header="Choisir un environnement" --prompt="Switch > ")
            [[ -z "$profile" ]] && return 0
        else
            _ui_msg_info "Profils disponibles:"
            local i=1
            for p in "${profiles[@]}"; do
                printf "  ${_ui_bold}%d)${_ui_nc} %s\n" $i "$p"
                ((i++))
            done
            echo ""
            echo -n "Numero: "
            read choice
            [[ "$choice" =~ ^[0-9]+$ ]] && profile="${profiles[$choice]}"
            [[ -z "$profile" ]] && return 0
        fi
    fi

    local profile_file="$profiles_dir/${profile}.zsh"
    if [[ ! -f "$profile_file" ]]; then
        _ui_msg_fail "Profil '$profile' introuvable ($profile_file)"
        return 1
    fi

    source "$profile_file"
    _ui_msg_ok "Environnement '$profile' active"
}
