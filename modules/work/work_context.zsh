# ==============================================================================
# Work Context Detection
# ==============================================================================
# Detection automatique du contexte professionnel via test reseau interne
# Cache de 5 minutes pour eviter les appels reseau repetes
# Configuration via env.d/work.zsh ou config.zsh
# ==============================================================================

# --- Configuration (surchargeable via env.d/work.zsh) ---
_WORK_NEXUS_URL="${ZANVIL_WORK_NEXUS_URL:-}"
_WORK_CACHE_FILE="${ZANVIL_DIR:-$HOME/.zanvil}/.work_context_cache"
_WORK_CACHE_TTL="${ZANVIL_WORK_CACHE_TTL:-300}"       # 5 minutes en secondes
_WORK_TIMEOUT="${ZANVIL_WORK_TIMEOUT:-2}"              # Timeout en secondes pour le test

# --- Fonctions internes ---

# Retourne le timestamp actuel en secondes
_work_timestamp() {
    date +%s
}

# Verifie si le cache est encore valide
_work_cache_valid() {
    [[ ! -f "$_WORK_CACHE_FILE" ]] && return 1

    local cached_time cached_value
    cached_time=$(head -1 "$_WORK_CACHE_FILE" 2>/dev/null)
    cached_value=$(tail -1 "$_WORK_CACHE_FILE" 2>/dev/null)

    [[ -z "$cached_time" ]] && return 1

    local now=$(_work_timestamp)
    local age=$((now - cached_time))

    if (( age < _WORK_CACHE_TTL )); then
        # Cache valide, retourne la valeur cachee
        [[ "$cached_value" == "true" ]] && return 0 || return 1
    fi

    return 1  # Cache expire
}

# Met a jour le cache
_work_cache_write() {
    local value=$1
    echo "$(_work_timestamp)" > "$_WORK_CACHE_FILE"
    echo "$value" >> "$_WORK_CACHE_FILE"
}

# Test reel d'acces au Nexus interne
_work_test_nexus() {
    [[ -z "$_WORK_NEXUS_URL" ]] && return 1
    if command -v curl &>/dev/null; then
        local _curl_opts="-s --connect-timeout $_WORK_TIMEOUT --max-time $_WORK_TIMEOUT"
        [[ -n "$SSL_CERT_FILE" ]] && _curl_opts+=" --cacert $SSL_CERT_FILE"
        curl $_curl_opts -o /dev/null -w "%{http_code}" \
            "$_WORK_NEXUS_URL" 2>/dev/null | grep -q "^[23]"
        return $?
    elif command -v wget &>/dev/null; then
        wget -q --spider --timeout="$_WORK_TIMEOUT" "$_WORK_NEXUS_URL" 2>/dev/null
        return $?
    fi
    return 1
}

# --- Fonctions publiques ---

# Teste si on est dans le contexte Work (avec cache)
work_is_context() {
    # Verifier le cache d'abord
    if _work_cache_valid; then
        return 0
    fi

    # Verifier si le cache existe mais est "false"
    if [[ -f "$_WORK_CACHE_FILE" ]]; then
        local cached_time cached_value
        cached_time=$(head -1 "$_WORK_CACHE_FILE" 2>/dev/null)
        cached_value=$(tail -1 "$_WORK_CACHE_FILE" 2>/dev/null)
        local now=$(_work_timestamp)
        local age=$((now - cached_time))

        if (( age < _WORK_CACHE_TTL )) && [[ "$cached_value" == "false" ]]; then
            return 1
        fi
    fi

    # Test reel
    if _work_test_nexus; then
        _work_cache_write "true"
        return 0
    else
        _work_cache_write "false"
        return 1
    fi
}

# Force la re-detection (invalide le cache)
work_refresh() {
    rm -f "$_WORK_CACHE_FILE"
    if work_is_context; then
        echo "Contexte Work detecte - fichiers dechiffres"
        work_init
    else
        echo "Hors contexte Work"
    fi
}

# Initialise le contexte Work (dechiffre les fichiers si necessaire)
work_init() {
    local zanvil_dir="${ZANVIL_DIR:-$HOME/.zanvil}"
    local decrypted_count=0

    # Verifier que sops est disponible
    if ! command -v sops &>/dev/null; then
        return 1
    fi

    # Same place as mise_hooks.zsh and .gitignore: secrets/work/
    local work_dir="$zanvil_dir/secrets/work" f= tmp=

    # Decrypt to a private temp file, then rename: a failed sops run used to leave an
    # empty file that blocked every retry (hence -s, which also retries those).
    for f in settings.xml certificates_unix.sh; do
        [[ -f "$work_dir/$f.enc" && ! -s "$work_dir/$f" ]] || continue
        tmp=$(umask 077; mktemp "$work_dir/.$f.XXXXXX") || continue
        if (umask 077; sops -d "$work_dir/$f.enc" >| "$tmp" 2>/dev/null) && [[ -s "$tmp" ]]; then
            [[ "$f" == *.sh ]] && chmod 700 "$tmp"
            mv -f "$tmp" "$work_dir/$f" && ((decrypted_count++))
        else
            rm -f "$tmp"
        fi
    done

    # Activer le module GitLab si en contexte
    export ZANVIL_MODULE_GITLAB=true

    return 0
}

# Affiche l'etat du contexte Work
work_status() {
    local zanvil_dir="${ZANVIL_DIR:-$HOME/.zanvil}"

    _ui_header "Contexte Work"

    # Statut de la detection
    if work_is_context; then
        _ui_section "Reseau" "${_ui_green}Connecte (Nexus accessible)${_ui_nc}"
    else
        _ui_section "Reseau" "${_ui_red}Non connecte${_ui_nc}"
    fi

    # Statut du cache
    if [[ -f "$_WORK_CACHE_FILE" ]]; then
        local cached_time cached_value
        cached_time=$(head -1 "$_WORK_CACHE_FILE" 2>/dev/null)
        cached_value=$(tail -1 "$_WORK_CACHE_FILE" 2>/dev/null)
        local now=$(_work_timestamp)
        local age=$((now - cached_time))
        local remaining=$((_WORK_CACHE_TTL - age))

        if (( remaining > 0 )); then
            _ui_section "Cache" "Valide (expire dans ${remaining}s)"
        else
            _ui_section "Cache" "Expire"
        fi
    else
        _ui_section "Cache" "Non initialise"
    fi

    echo ""
    echo -e "${_ui_bold}Fichiers${_ui_nc}"
    _ui_separator 44

    # Statut des fichiers chiffres/dechiffres
    local work_dir="$zanvil_dir/secrets/work"
    local files=("settings.xml" "certificates_unix.sh")
    for file in "${files[@]}"; do
        local enc_file="$work_dir/${file}.enc"
        local dec_file="$work_dir/$file"

        if [[ -f "$dec_file" && -f "$enc_file" ]]; then
            echo -e "  $file: ${_ui_green}Dechiffre${_ui_nc}"
        elif [[ -f "$enc_file" ]]; then
            echo -e "  $file: ${_ui_yellow}Chiffre (non dechiffre)${_ui_nc}"
        elif [[ -f "$dec_file" ]]; then
            echo -e "  $file: ${_ui_yellow}En clair (non chiffre)${_ui_nc}"
        else
            echo -e "  $file: ${_ui_red}Absent${_ui_nc}"
        fi
    done

    echo ""
    echo -e "${_ui_bold}Modules${_ui_nc}"
    _ui_separator 44
    _ui_section "GitLab" "${ZANVIL_MODULE_GITLAB:-false}"

    # Mise
    if command -v mise &> /dev/null; then
        _ui_section "Mise" "Installe ($(mise --version 2>/dev/null | awk '{print $1}'))"
    else
        _ui_section "Mise" "Non installe"
    fi

    # Volet Elasticsearch (defini dans elasticsearch.zsh)
    (( $+functions[_work_es_status_section] )) && _work_es_status_section

    # Volet Merch (defini dans merch.zsh)
    (( $+functions[_work_merch_status_section] )) && _work_merch_status_section
}

# --- Auto-initialisation au chargement ---
# Ne s'execute que si on detecte le contexte Work (test rapide via cache ou reseau)
if work_is_context; then
    work_init
fi
