[[ "${ZANVIL_MODULE_KUBE:-}" != "true" ]] && return 0

# ==============================================================================
# Kube Config Manager - Gestion des fichiers kubeconfig
# ==============================================================================
# Fonctions pour charger/selectionner des configurations Kubernetes
# Supporte le chiffrement via sops/age
# ==============================================================================

# --- Configuration ---
KUBE_DIR="$HOME/.kube"
KUBE_CONFIGS_DIR="$KUBE_DIR/configs.d"
KUBE_MINIMAL_CONFIG="$KUBE_DIR/config.minimal.yml"
KUBE_SOPS_SOURCE="$ZANVIL_DIR/secrets/kube"
KUBE_SELECTION_FILE="$KUBE_DIR/.kubeconfig_selection"
KUBE_ALIASES_FILE="$KUBE_DIR/.context_aliases"

# --- Fonctions internes ---

# Sauvegarde la selection KUBECONFIG actuelle
_kube_save_selection() {
    if [[ -n "$KUBECONFIG" ]]; then
        echo "$KUBECONFIG" > "$KUBE_SELECTION_FILE"
        chmod 600 "$KUBE_SELECTION_FILE"
    elif [[ -f "$KUBE_SELECTION_FILE" ]]; then
        rm -f "$KUBE_SELECTION_FILE"
    fi
}

# Restaure la selection KUBECONFIG sauvegardee
_kube_restore_selection() {
    if [[ -f "$KUBE_SELECTION_FILE" ]]; then
        local saved_config config
        local -a configs
        saved_config=$(command cat "$KUBE_SELECTION_FILE")
        # Verifie que tous les fichiers existent encore
        local valid_configs=""
        IFS=':' read -rA configs <<< "$saved_config"
        for config in "${configs[@]}"; do
            if [[ -f "$config" ]]; then
                if [[ -n "$valid_configs" ]]; then
                    valid_configs="$valid_configs:$config"
                else
                    valid_configs="$config"
                fi
            fi
        done
        if [[ -n "$valid_configs" ]]; then
            export KUBECONFIG="$valid_configs"
            return 0
        fi
    fi
    return 1
}

# Verifie que les outils necessaires sont installes
_kube_check_deps() {
    if ! command -v kubectl &> /dev/null; then
        echo "kubectl n'est pas installe." >&2
        return 1
    fi
    return 0
}

# Verifie si sops/age sont disponibles
_kube_has_sops() {
    command -v sops &> /dev/null && command -v age &> /dev/null
}

# Dechiffre un fichier .sops vers la destination
_kube_decrypt_sops() {
    local src="$1"
    local dest="$2"

    if ! command -v sops &> /dev/null; then
        echo "sops non installe, impossible de dechiffrer $src" >&2
        return 1
    fi
    if ! command -v age &> /dev/null; then
        echo "age non installe, impossible de dechiffrer $src" >&2
        return 1
    fi

    # umask 077 : le fichier dechiffre ne doit jamais exister lisible par les autres, meme
    # le temps d'un chmod.
    if (umask 077; sops -d "$src" > "$dest") 2>/dev/null; then
        chmod 600 "$dest"
        return 0
    else
        _ui_msg_fail "Echec du dechiffrement de $(basename "$src")"
        rm -f "$dest"
        return 1
    fi
}

# Liste toutes les configs disponibles (dechiffrees + locales)
_kube_list_configs() {
    local configs=()

    # Config minimale (toujours en premier)
    if [[ -f "$KUBE_MINIMAL_CONFIG" ]]; then
        configs+=("config.minimal.yml")
    fi

    # Configs dans configs.d/ (tous les fichiers réguliers)
    if [[ -d "$KUBE_CONFIGS_DIR" ]]; then
        for f in "$KUBE_CONFIGS_DIR"/*(N.); do
            configs+=("configs.d/${f:t}")
        done
    fi

    printf '%s\n' "${configs[@]}"
}

# Verifie si une config est actuellement chargee dans KUBECONFIG
_kube_is_loaded() {
    local config_path="$1"
    [[ ":$KUBECONFIG:" == *":$config_path:"* ]]
}

# Resout un alias de contexte kube vers le nom complet
# Usage: _kube_resolve_alias "dev" -> "aks-org-cluster-dev"
_kube_resolve_alias() {
    local alias_name="$1"
    [[ ! -f "$KUBE_ALIASES_FILE" ]] && echo "$alias_name" && return
    local resolved
    resolved=$(grep "^${alias_name}=" "$KUBE_ALIASES_FILE" 2>/dev/null | head -1 | cut -d= -f2-)
    echo "${resolved:-$alias_name}"
}

# Resout un contexte complet vers son alias (inverse)
_kube_get_alias() {
    local context="$1"
    [[ ! -f "$KUBE_ALIASES_FILE" ]] && echo "$context" && return
    local alias_name
    alias_name=$(grep "=${context}$" "$KUBE_ALIASES_FILE" 2>/dev/null | head -1 | cut -d= -f1)
    echo "${alias_name:-$context}"
}

# Demande et enregistre un alias pour un contexte
_kube_ask_alias() {
    local context="$1"
    # Verifier si un alias existe deja
    local existing=$(_kube_get_alias "$context")
    if [[ "$existing" != "$context" ]]; then
        return 0
    fi

    echo ""
    echo -e "${_ui_cyan}Contexte:${_ui_nc} $context"
    echo -n "Alias court (vide = pas d'alias): "
    local alias_input
    read alias_input
    if [[ -n "$alias_input" ]]; then
        echo "${alias_input}=${context}" >> "$KUBE_ALIASES_FILE"
        _ui_msg_ok "Alias '${alias_input}' enregistre pour ${context}"
    fi
}

# Liste les alias enregistres
kube_aliases() {
    if [[ ! -f "$KUBE_ALIASES_FILE" ]] || [[ ! -s "$KUBE_ALIASES_FILE" ]]; then
        _ui_msg_info "Aucun alias configure"
        echo -e "  ${_ui_dim}Les alias sont demandes a l'ajout de config (kube_azure, kube_aws, etc.)${_ui_nc}"
        echo -e "  ${_ui_dim}Ou ajoutez manuellement: echo 'app-dev=contexte-complet' >> ~/.kube/.context_aliases${_ui_nc}"
        return 0
    fi

    _ui_header "Kube Aliases"
    printf "${_ui_bold}%-16s %s${_ui_nc}\n" "Alias" "Contexte"
    _ui_separator
    while IFS='=' read -r alias_name context; do
        [[ -z "$alias_name" || "$alias_name" == \#* ]] && continue
        printf "  ${_ui_green}%-14s${_ui_nc} %s\n" "$alias_name" "$context"
    done < "$KUBE_ALIASES_FILE"
}

# --- Fonctions publiques ---

# Initialise l'environnement kube (cree les dossiers, dechiffre si necessaire)
kube_init() {
    # Creation des dossiers
    [[ ! -d "$KUBE_DIR" ]] && mkdir -p "$KUBE_DIR"
    [[ ! -d "$KUBE_CONFIGS_DIR" ]] && mkdir -p "$KUBE_CONFIGS_DIR"

    # Dechiffrement des fichiers sops si presents
    if [[ -d "$KUBE_SOPS_SOURCE" ]] && _kube_has_sops; then
        local sops_files=("$KUBE_SOPS_SOURCE"/*.sops.yml(N) "$KUBE_SOPS_SOURCE"/*.sops.yaml(N))
        for sops_file in "${sops_files[@]}"; do
            [[ ! -f "$sops_file" ]] && continue

            local basename="${sops_file:t}"
            # Retire l'extension .sops.yml ou .sops.yaml
            local dest_name=
            if [[ "$basename" == *.sops.yml ]]; then
                dest_name="${basename%.sops.yml}.yml"
            elif [[ "$basename" == *.sops.yaml ]]; then
                dest_name="${basename%.sops.yaml}.yaml"
            else
                # Fallback: retire juste .sops
                dest_name="${basename%.sops}"
            fi

            local dest_path="$KUBE_DIR/$dest_name"

            if [[ ! -f "$dest_path" ]] || [[ "$sops_file" -nt "$dest_path" ]]; then
                echo "Dechiffrement de $basename..."
                _kube_decrypt_sops "$sops_file" "$dest_path"
            fi
        done
    fi

    # Charge la config minimale par defaut
    if [[ -f "$KUBE_MINIMAL_CONFIG" ]]; then
        export KUBECONFIG="$KUBE_MINIMAL_CONFIG"
        echo "Config minimale chargee: $KUBE_MINIMAL_CONFIG"
    else
        echo "Aucune config minimale trouvee dans $KUBE_MINIMAL_CONFIG"
    fi
}

# Selecteur interactif de configs avec fzf
kube_select() {
    if ! command -v fzf &> /dev/null; then
        echo "fzf est requis pour cette fonction." >&2
        echo "Utilisez 'kube_add <fichier>' pour ajouter manuellement." >&2
        return 1
    fi

    local configs=()
    local display_lines=()

    # Config minimale
    if [[ -f "$KUBE_MINIMAL_CONFIG" ]]; then
        configs+=("$KUBE_MINIMAL_CONFIG")
        if _kube_is_loaded "$KUBE_MINIMAL_CONFIG"; then
            display_lines+=("● config.minimal.yml (base)")
        else
            display_lines+=("○ config.minimal.yml (base)")
        fi
    fi

    # Configs additionnelles
    if [[ -d "$KUBE_CONFIGS_DIR" ]]; then
        for f in "$KUBE_CONFIGS_DIR"/*(N.); do
            configs+=("$f")
            local name="${f:t}"
            if _kube_is_loaded "$f"; then
                display_lines+=("● $name")
            else
                display_lines+=("○ $name")
            fi
        done
    fi

    if [[ ${#configs[@]} -eq 0 ]]; then
        echo "Aucune configuration trouvee."
        echo "Placez vos fichiers dans: $KUBE_CONFIGS_DIR/"
        return 1
    fi

    # Selection avec fzf
    local header="●/○ = etat actuel | TAB: toggle | Ctrl-A: tout | Ctrl-N: rien"
    local selected
    selected=$(printf '%s\n' "${display_lines[@]}" | fzf --multi \
        --header="$header" \
        --prompt="Configs > " \
        --bind="ctrl-a:select-all" \
        --bind="ctrl-n:deselect-all")

    if [[ -z "$selected" ]]; then
        echo "Selection annulee. KUBECONFIG inchange."
        return 0
    fi

    # Construction du nouveau KUBECONFIG
    local new_kubeconfig=""
    local line clean_name i

    while IFS= read -r line; do
        # Extrait le nom (retire le prefixe ● ou ○)
        clean_name="${line#[●○] }"

        # Trouve le chemin complet
        for ((i=1; i<=${#display_lines[@]}; i++)); do
            if [[ "${display_lines[$i]#[●○] }" == "$clean_name" ]]; then
                new_kubeconfig="${new_kubeconfig:+$new_kubeconfig:}${configs[$i]}"
                break
            fi
        done
    done <<< "$selected"

    if [[ -z "$new_kubeconfig" ]]; then
        unset KUBECONFIG
        _kube_save_selection
        echo "KUBECONFIG vide (utilise ~/.kube/config par defaut)."
    else
        export KUBECONFIG="$new_kubeconfig"
        _kube_save_selection
        echo "KUBECONFIG mis a jour:"
        kube_status
    fi
}

# Affiche les configs actuellement chargees
kube_status() {
    _ui_header "Kubernetes Status"

    # Configs actives
    _ui_section "Configs" ""
    if [[ -z "$KUBECONFIG" ]]; then
        echo -e "  ${_ui_dim}(aucune - utilise ~/.kube/config par defaut)${_ui_nc}"
    else
        IFS=':' read -rA configs <<< "$KUBECONFIG"
        for config in "${configs[@]}"; do
            if [[ -f "$config" ]]; then
                _ui_msg_ok "$(basename "$config")"
            else
                _ui_msg_fail "$(basename "$config") (MANQUANT)"
            fi
        done
    fi

    # Infos kubectl si disponible
    if command -v kubectl &> /dev/null; then
        local ctx ns server_version pods

        ctx=$(kubectl config current-context 2>/dev/null)
        if [[ -n "$ctx" ]]; then
            _ui_section "Contexte" "$ctx"

            ns=$(kubectl config view --minify --output 'jsonpath={..namespace}' 2>/dev/null)
            _ui_section "Namespace" "${ns:-default}"

            # Version serveur (avec timeout court)
            server_version=$(kubectl version --short 2>/dev/null | grep -i "server" | awk '{print $NF}')
            [[ -z "$server_version" ]] && server_version=$(kubectl version -o json 2>/dev/null | grep -A1 '"server"' | grep gitVersion | awk -F'"' '{print $4}')
            [[ -n "$server_version" ]] && _ui_section "Cluster" "$server_version"

            # Pods running dans le namespace courant
            pods=$(kubectl get pods --no-headers --field-selector=status.phase=Running 2>/dev/null | wc -l | tr -d ' ')
            [[ -n "$pods" && "$pods" != "0" ]] && _ui_section "Pods running" "$pods"
        else
            _ui_msg_warn "Aucun contexte actif"
        fi
    else
        _ui_msg_warn "kubectl non installe"
    fi

    _ui_separator
}

# Ajoute une config a KUBECONFIG
kube_add() {
    local config_file="$1"

    if [[ -z "$config_file" ]]; then
        echo "Usage: kube_add <fichier_config>" >&2
        return 1
    fi

    # Resout le chemin absolu
    if [[ ! "$config_file" = /* ]]; then
        config_file="$PWD/$config_file"
    fi

    if [[ ! -f "$config_file" ]]; then
        echo "Fichier non trouve: $config_file" >&2
        return 1
    fi

    if _kube_is_loaded "$config_file"; then
        echo "Config deja chargee: $config_file"
        return 0
    fi

    # Never persist the per-shell copy: add to the files it was made from
    [[ -n "${_ZANVIL_KUBE_PRIVATE:-}" && "$KUBECONFIG" == "$_ZANVIL_KUBE_PRIVATE" ]] && KUBECONFIG=$_ZANVIL_KUBE_SHARED
    if [[ -n "$KUBECONFIG" ]]; then
        export KUBECONFIG="$KUBECONFIG:$config_file"
    else
        export KUBECONFIG="$config_file"
    fi

    _kube_save_selection
    echo "Config ajoutee: $config_file"
}

# Remet KUBECONFIG a la config minimale uniquement
kube_reset() {
    if [[ -f "$KUBE_MINIMAL_CONFIG" ]]; then
        export KUBECONFIG="$KUBE_MINIMAL_CONFIG"
        _kube_save_selection
        echo "KUBECONFIG reinitialise a la config minimale."
    else
        unset KUBECONFIG
        _kube_save_selection
        echo "KUBECONFIG vide (utilise ~/.kube/config par defaut)."
    fi
}

# Liste les configs disponibles
kube_list() {
    echo "Configs disponibles:"
    echo ""

    if [[ -f "$KUBE_MINIMAL_CONFIG" ]]; then
        if _kube_is_loaded "$KUBE_MINIMAL_CONFIG"; then
            echo "  [ACTIF] $KUBE_MINIMAL_CONFIG"
        else
            echo "         $KUBE_MINIMAL_CONFIG"
        fi
    fi

    if [[ -d "$KUBE_CONFIGS_DIR" ]]; then
        for f in "$KUBE_CONFIGS_DIR"/*(N.); do
            if _kube_is_loaded "$f"; then
                echo "  [ACTIF] $f"
            else
                echo "          $f"
            fi
        done
    fi

    # Fichiers sops non dechiffres
    if [[ -d "$KUBE_SOPS_SOURCE" ]]; then
        local has_sops=false
        for f in "$KUBE_SOPS_SOURCE"/*.sops(N) "$KUBE_SOPS_SOURCE"/*.sops.yml(N) "$KUBE_SOPS_SOURCE"/*.sops.yaml(N); do
            [[ ! -f "$f" ]] && continue
            if ! $has_sops; then
                echo ""
                echo "Fichiers chiffres (utilisez kube_init pour dechiffrer):"
                has_sops=true
            fi
            echo "          $f"
        done
    fi
}

# Chiffre une config existante avec sops/age
kube_encrypt() {
    local config_file="$1"

    if [[ -z "$config_file" ]]; then
        echo "Usage: kube_encrypt <fichier_config>" >&2
        return 1
    fi

    if ! _kube_has_sops; then
        echo "sops et age sont requis pour le chiffrement." >&2
        return 1
    fi

    if [[ ! -f "$config_file" ]]; then
        echo "Fichier non trouve: $config_file" >&2
        return 1
    fi

    # Cree le dossier kube/ dans zanvil si necessaire
    [[ ! -d "$KUBE_SOPS_SOURCE" ]] && mkdir -p "$KUBE_SOPS_SOURCE"

    local basename="${config_file:t}"
    local dest="$KUBE_SOPS_SOURCE/${basename%.yml}.sops.yml"
    dest="${dest%.yaml}.sops.yml"

    if sops -e "$config_file" > "$dest"; then
        chmod 600 "$dest"
        echo "Fichier chiffre: $dest"
        echo "Vous pouvez maintenant le versionner dans Git."
    else
        echo "Echec du chiffrement." >&2
        return 1
    fi
}

# ==============================================================================
# Azure AKS - Recuperation dynamique des credentials
# ==============================================================================

# Configuration des clusters Azure AKS (surchargeable via config.zsh)
# Format: "label:subscription:resource-group:cluster-name"
# Definir _KUBE_AZ_CLUSTERS dans env.d/kube.zsh ou config.zsh pour personnaliser
if [[ -z "${_KUBE_AZ_CLUSTERS+x}" ]]; then
    # Aucun cluster preconfigure par defaut.
    # Definir _KUBE_AZ_CLUSTERS dans env.d/kube.zsh ou config.zsh.
    # Format : "label:subscription:resource-group:cluster-name"
    _KUBE_AZ_CLUSTERS=()
fi

# Verifie les dependances Azure
_kube_az_check_deps() {
    local missing=()
    command -v az &> /dev/null || missing+=("az")
    command -v kubelogin &> /dev/null || missing+=("kubelogin")
    command -v kubectl &> /dev/null || missing+=("kubectl")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Outils manquants: ${missing[*]}" >&2
        echo "Installez-les via: brew install azure-cli kubelogin kubectl" >&2
        return 1
    fi
    return 0
}

# Verifie la connexion Azure et retourne les infos du compte
_kube_az_check_login() {
    local account_info
    account_info=$(az account show 2>/dev/null)

    if [[ $? -ne 0 ]] || [[ -z "$account_info" ]]; then
        return 1
    fi

    echo "$account_info"
    return 0
}

# Affiche les infos du compte Azure connecte
_kube_az_show_account() {
    local account_info="$1"
    local user_name=$(echo "$account_info" | jq -r '.user.name // "inconnu"')
    local user_type=$(echo "$account_info" | jq -r '.user.type // "inconnu"')
    local tenant=$(echo "$account_info" | jq -r '.tenantId // "inconnu"')
    local subscription=$(echo "$account_info" | jq -r '.name // "inconnu"')

    echo "Compte Azure connecte:"
    echo "  Utilisateur: $user_name ($user_type)"
    echo "  Subscription: $subscription"
    echo "  Tenant: ${tenant:0:8}..."
    echo ""
}

# Recupere les credentials pour un cluster Azure AKS
kube_azure() {
    if ! _kube_az_check_deps; then
        return 1
    fi

    # Verifier la connexion Azure
    local account_info
    account_info=$(_kube_az_check_login)

    if [[ $? -ne 0 ]]; then
        echo "Vous n'etes pas connecte a Azure." >&2
        echo ""
        read -q "reply?Lancer 'az login' maintenant? [y/N] "
        echo ""
        if [[ "$reply" == "y" ]]; then
            az login
            # Re-verifier apres login
            account_info=$(_kube_az_check_login)
            if [[ $? -ne 0 ]]; then
                echo "Echec de la connexion Azure." >&2
                return 1
            fi
        else
            return 1
        fi
    fi

    # Afficher le compte connecte
    _kube_az_show_account "$account_info"

    local cluster_label="$1"

    # Mode interactif si pas d'argument
    if [[ -z "$cluster_label" ]]; then
        if ! command -v fzf &> /dev/null; then
            echo "Usage: kube_azure <cluster>" >&2
            echo "Clusters disponibles:" >&2
            for entry in "${_KUBE_AZ_CLUSTERS[@]}"; do
                echo "  - ${entry%%:*}" >&2
            done
            return 1
        fi

        # Selection interactive avec fzf
        local labels=()
        for entry in "${_KUBE_AZ_CLUSTERS[@]}"; do
            labels+=("${entry%%:*}")
        done

        cluster_label=$(printf '%s\n' "${labels[@]}" | fzf --header="Selectionner un cluster Azure AKS" --prompt="Cluster > ")

        if [[ -z "$cluster_label" ]]; then
            echo "Selection annulee."
            return 0
        fi
    fi

    # Trouver le cluster dans la config
    local found=""
    for entry in "${_KUBE_AZ_CLUSTERS[@]}"; do
        if [[ "${entry%%:*}" == "$cluster_label" ]]; then
            found="$entry"
            break
        fi
    done

    if [[ -z "$found" ]]; then
        echo "Cluster '$cluster_label' non trouve." >&2
        echo "Clusters disponibles:" >&2
        for entry in "${_KUBE_AZ_CLUSTERS[@]}"; do
            echo "  - ${entry%%:*}" >&2
        done
        return 1
    fi

    # Parser l'entree
    local subscription resource_group cluster_name
    IFS=':' read -r _ subscription resource_group cluster_name <<< "$found"

    local kubeconfig_file="$KUBE_CONFIGS_DIR/kubeconfig-${cluster_label}.yml"

    echo "Recuperation des credentials pour $cluster_label..."
    echo "  Subscription: $subscription"
    echo "  Resource Group: $resource_group"
    echo "  Cluster: $cluster_name"

    # Recuperer les credentials
    if ! az aks get-credentials \
        --subscription "$subscription" \
        --resource-group "$resource_group" \
        --name "$cluster_name" \
        --file "$kubeconfig_file" \
        --overwrite-existing; then
        echo "Echec de la recuperation des credentials." >&2
        return 1
    fi
    chmod 600 "$kubeconfig_file"

    # Convertir pour kubelogin
    echo "Conversion pour Azure CLI auth..."
    if ! KUBECONFIG="$kubeconfig_file" kubelogin convert-kubeconfig -l azurecli; then
        echo "Echec de la conversion kubelogin." >&2
        return 1
    fi

    echo ""
    echo "Config creee: $kubeconfig_file"

    # Demander un alias pour ce contexte
    local ctx_name
    ctx_name=$(KUBECONFIG="$kubeconfig_file" kubectl config current-context 2>/dev/null)
    [[ -n "$ctx_name" ]] && _kube_ask_alias "$ctx_name"

    # Proposer d'ajouter a KUBECONFIG
    echo ""
    read -q "reply?Ajouter a KUBECONFIG actuel? [y/N] "
    echo ""
    if [[ "$reply" == "y" ]]; then
        kube_add "$kubeconfig_file"
    fi
}

# Affiche le statut de connexion Azure
kube_azure_status() {
    if ! command -v az &> /dev/null; then
        echo "Azure CLI non installe." >&2
        return 1
    fi

    local account_info
    account_info=$(_kube_az_check_login)

    if [[ $? -ne 0 ]]; then
        echo "Non connecte a Azure."
        echo "Utilisez 'az login' pour vous connecter."
        return 1
    fi

    _kube_az_show_account "$account_info"

    # Afficher les subscriptions disponibles
    echo "Subscriptions disponibles:"
    az account list --query "[].{Name:name, ID:id, Default:isDefault}" -o table 2>/dev/null
}

# Liste les clusters Azure disponibles
kube_azure_list() {
    echo "Clusters Azure AKS disponibles:"
    echo ""

    local current_group=""
    for entry in "${_KUBE_AZ_CLUSTERS[@]}"; do
        local label="${entry%%:*}"
        local group="${label%%-*}"

        # Affiche le header du groupe
        if [[ "$group" != "$current_group" ]]; then
            [[ -n "$current_group" ]] && echo ""
            echo "  ${group:u}:"  # :u = uppercase
            current_group="$group"
        fi

        # Verifie si le fichier existe deja
        local kubeconfig_file="$KUBE_CONFIGS_DIR/kubeconfig-${label}.yml"
        if [[ -f "$kubeconfig_file" ]]; then
            echo "    [x] $label"
        else
            echo "    [ ] $label"
        fi
    done

    echo ""
    echo "Usage: kube_azure [cluster]"
}

# ==============================================================================
# AWS EKS - Recuperation dynamique des credentials
# ==============================================================================

# Verifie les dependances AWS
_kube_aws_check_deps() {
    local missing=()
    command -v aws &> /dev/null || missing+=("aws")
    command -v kubectl &> /dev/null || missing+=("kubectl")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Outils manquants: ${missing[*]}" >&2
        echo "Installez-les via: brew install awscli kubectl" >&2
        return 1
    fi
    return 0
}

# Recupere les credentials pour un cluster AWS EKS
kube_aws() {
    if ! _kube_aws_check_deps; then
        return 1
    fi

    # Verifier la connexion AWS
    if ! aws sts get-caller-identity &> /dev/null; then
        echo "Vous n'etes pas connecte a AWS." >&2
        echo "Utilisez 'aws configure' ou definissez AWS_PROFILE." >&2
        return 1
    fi

    local cluster_name="$1"
    local region="${2:-${AWS_DEFAULT_REGION:-eu-west-1}}"

    # Mode interactif si pas d'argument
    if [[ -z "$cluster_name" ]]; then
        echo "Recuperation des clusters EKS dans $region..."

        local clusters=$(aws eks list-clusters --region "$region" --query 'clusters[]' --output text 2>/dev/null)

        if [[ -z "$clusters" ]]; then
            echo "Aucun cluster EKS trouve dans $region." >&2
            return 1
        fi

        if command -v fzf &> /dev/null; then
            cluster_name=$(echo "$clusters" | tr '\t' '\n' | fzf --header="Clusters AWS EKS ($region)" --prompt="Cluster > ")
        else
            echo "Clusters disponibles:"
            echo "$clusters" | tr '\t' '\n' | nl
            echo -n "Numero ou nom: "
            read choice
            if [[ "$choice" =~ ^[0-9]+$ ]]; then
                cluster_name=$(echo "$clusters" | tr '\t' '\n' | sed -n "${choice}p")
            else
                cluster_name="$choice"
            fi
        fi

        [[ -z "$cluster_name" ]] && return 0
    fi

    local kubeconfig_file="$KUBE_CONFIGS_DIR/kubeconfig-eks-${cluster_name}.yml"

    echo "Recuperation des credentials pour $cluster_name..."
    echo "  Region: $region"

    if ! aws eks update-kubeconfig \
        --name "$cluster_name" \
        --region "$region" \
        --kubeconfig "$kubeconfig_file"; then
        echo "Echec de la recuperation des credentials." >&2
        return 1
    fi
    chmod 600 "$kubeconfig_file"

    echo ""
    echo "Config creee: $kubeconfig_file"

    # Demander un alias pour ce contexte
    local ctx_name
    ctx_name=$(KUBECONFIG="$kubeconfig_file" kubectl config current-context 2>/dev/null)
    [[ -n "$ctx_name" ]] && _kube_ask_alias "$ctx_name"

    # Proposer d'ajouter a KUBECONFIG
    echo ""
    echo -n "Ajouter a KUBECONFIG actuel? [y/N] "
    read -r reply
    if [[ "$reply" == "y" || "$reply" == "Y" ]]; then
        kube_add "$kubeconfig_file"
    fi
}

# Liste les clusters AWS EKS
kube_aws_list() {
    if ! _kube_aws_check_deps; then
        return 1
    fi

    local region="${1:-${AWS_DEFAULT_REGION:-eu-west-1}}"

    echo "Clusters AWS EKS ($region):"
    echo "──────────────────────────────────────────"

    local clusters=$(aws eks list-clusters --region "$region" --query 'clusters[]' --output text 2>/dev/null)

    if [[ -z "$clusters" ]]; then
        echo "  (aucun cluster trouve)"
        return 0
    fi

    echo "$clusters" | tr '\t' '\n' | while read -r cluster; do
        local kubeconfig_file="$KUBE_CONFIGS_DIR/kubeconfig-eks-${cluster}.yml"
        if [[ -f "$kubeconfig_file" ]]; then
            echo "  [x] $cluster"
        else
            echo "  [ ] $cluster"
        fi
    done

    echo "──────────────────────────────────────────"
    echo "Usage: kube_aws [cluster] [region]"
}

# ==============================================================================
# GCP GKE - Recuperation dynamique des credentials
# ==============================================================================

# Verifie les dependances GCP
_kube_gcp_check_deps() {
    local missing=()
    command -v gcloud &> /dev/null || missing+=("gcloud")
    command -v kubectl &> /dev/null || missing+=("kubectl")

    if [[ ${#missing[@]} -gt 0 ]]; then
        echo "Outils manquants: ${missing[*]}" >&2
        echo "Installez-les via: brew install google-cloud-sdk kubectl" >&2
        return 1
    fi
    return 0
}

# Recupere les credentials pour un cluster GCP GKE
kube_gcp() {
    if ! _kube_gcp_check_deps; then
        return 1
    fi

    # Verifier la connexion GCP
    local account=$(gcloud config get-value account 2>/dev/null)
    if [[ -z "$account" || "$account" == "(unset)" ]]; then
        echo "Vous n'etes pas connecte a GCP." >&2
        echo "Utilisez 'gcloud auth login'." >&2
        return 1
    fi

    echo "Compte GCP: $account"

    local cluster_name="$1"
    local zone="$2"
    local project="${3:-$(gcloud config get-value project 2>/dev/null)}"

    # Mode interactif si pas d'argument
    if [[ -z "$cluster_name" ]]; then
        echo "Recuperation des clusters GKE..."

        local clusters=$(gcloud container clusters list --format="value(name,zone)" 2>/dev/null)

        if [[ -z "$clusters" ]]; then
            echo "Aucun cluster GKE trouve." >&2
            return 1
        fi

        if command -v fzf &> /dev/null; then
            local selected=$(echo "$clusters" | fzf --header="Clusters GCP GKE" --prompt="Cluster > ")
            cluster_name=$(echo "$selected" | awk '{print $1}')
            zone=$(echo "$selected" | awk '{print $2}')
        else
            echo "Clusters disponibles:"
            echo "$clusters" | nl
            echo -n "Numero: "
            read choice
            local line=$(echo "$clusters" | sed -n "${choice}p")
            cluster_name=$(echo "$line" | awk '{print $1}')
            zone=$(echo "$line" | awk '{print $2}')
        fi

        [[ -z "$cluster_name" ]] && return 0
    fi

    if [[ -z "$zone" ]]; then
        echo "Zone requise. Usage: kube_gcp <cluster> <zone> [project]" >&2
        return 1
    fi

    local kubeconfig_file="$KUBE_CONFIGS_DIR/kubeconfig-gke-${cluster_name}.yml"

    echo "Recuperation des credentials pour $cluster_name..."
    echo "  Zone: $zone"
    echo "  Project: $project"

    if ! KUBECONFIG="$kubeconfig_file" gcloud container clusters get-credentials "$cluster_name" \
        --zone "$zone" \
        --project "$project"; then
        echo "Echec de la recuperation des credentials." >&2
        return 1
    fi
    chmod 600 "$kubeconfig_file"

    echo ""
    echo "Config creee: $kubeconfig_file"

    # Demander un alias pour ce contexte
    local ctx_name
    ctx_name=$(KUBECONFIG="$kubeconfig_file" kubectl config current-context 2>/dev/null)
    [[ -n "$ctx_name" ]] && _kube_ask_alias "$ctx_name"

    # Proposer d'ajouter a KUBECONFIG
    echo ""
    echo -n "Ajouter a KUBECONFIG actuel? [y/N] "
    read -r reply
    if [[ "$reply" == "y" || "$reply" == "Y" ]]; then
        kube_add "$kubeconfig_file"
    fi
}

# Liste les clusters GCP GKE
kube_gcp_list() {
    if ! _kube_gcp_check_deps; then
        return 1
    fi

    echo "Clusters GCP GKE:"
    echo "──────────────────────────────────────────"

    local clusters=$(gcloud container clusters list --format="value(name,zone,status)" 2>/dev/null)

    if [[ -z "$clusters" ]]; then
        echo "  (aucun cluster trouve)"
        return 0
    fi

    echo "$clusters" | while read -r line; do
        local name=$(echo "$line" | awk '{print $1}')
        local zone=$(echo "$line" | awk '{print $2}')
        local cluster_status=$(echo "$line" | awk '{print $3}')
        local kubeconfig_file="$KUBE_CONFIGS_DIR/kubeconfig-gke-${name}.yml"

        if [[ -f "$kubeconfig_file" ]]; then
            printf "  [x] %-25s %s (%s)\n" "$name" "$zone" "$cluster_status"
        else
            printf "  [ ] %-25s %s (%s)\n" "$name" "$zone" "$cluster_status"
        fi
    done

    echo "──────────────────────────────────────────"
    echo "Usage: kube_gcp [cluster] [zone] [project]"
}

# Aide rapide
# Per-shell context: kube_switch and kube_ns work on a private copy of the effective
# kubeconfig, so switching in one tab leaves the other tabs (and the shared files) alone.
# ZANVIL_KUBE_PER_SHELL=false switches the shared kubeconfig, like before.
_kube_private_dir() {
    local tmp="${TMPDIR:-/tmp}"
    print -r -- "${tmp%/}/zanvil-kube-$UID"
}

_kube_use_private() {
    [[ "${ZANVIL_KUBE_PER_SHELL:-true}" == false ]] && return 0
    [[ -n "${_ZANVIL_KUBE_PRIVATE:-}" && "$KUBECONFIG" == "$_ZANVIL_KUBE_PRIVATE" ]] && return 0
    local dir f pid
    dir=$(_kube_private_dir)
    (umask 077; mkdir -p "$dir") || return 1
    # Never write credentials into a directory someone else could read
    if [[ ! -O "$dir" ]] || ! chmod 700 "$dir"; then
        _ui_msg_fail "$dir is not owned by the current user"
        return 1
    fi
    # Copies left by shells that died without running zshexit
    for f in "$dir"/<->.<->(N); do
        pid=${${f:t}%%.*}
        kill -0 "$pid" 2>/dev/null || command rm -f "$f"
    done
    # A new file per copy: a .zanvil.local that restores an older KUBECONFIG finds it intact
    f="$dir/$$.$(( ++_ZANVIL_KUBE_SEQ ))"
    # --flatten embeds relative cert paths and merges a KUBECONFIG list (first current-context wins)
    if ! (umask 077; command kubectl config view --flatten --raw >| "$f"); then
        command rm -f "$f"
        _ui_msg_fail "Could not copy the kubeconfig"
        return 1
    fi
    typeset -g _ZANVIL_KUBE_SHARED="$KUBECONFIG" _ZANVIL_KUBE_PRIVATE="$f"
    export KUBECONFIG="$f"
    autoload -Uz add-zsh-hook
    add-zsh-hook zshexit _kube_private_cleanup
}

_kube_private_cleanup() {
    command rm -f "$(_kube_private_dir)/$$".<->(N)
}

# Switch rapide de contexte Kubernetes
# Usage: kube_switch [context]  — interactif sans argument
kube_switch() {
    _kube_check_deps || return 1

    local target="$1"

    if [[ -z "$target" ]]; then
        # Selection interactive
        local contexts
        contexts=$(kubectl config get-contexts -o name 2>/dev/null)
        if [[ -z "$contexts" ]]; then
            _ui_msg_fail "Aucun contexte disponible"
            return 1
        fi

        local current
        current=$(kubectl config current-context 2>/dev/null)

        # Construire la liste avec alias
        local display_list=""
        while IFS= read -r ctx; do
            local alias_name=$(_kube_get_alias "$ctx")
            if [[ "$alias_name" != "$ctx" ]]; then
                display_list+="${alias_name}  (${ctx})\n"
            else
                display_list+="${ctx}\n"
            fi
        done <<< "$contexts"

        if command -v fzf &>/dev/null; then
            local selected
            selected=$(echo -e "$display_list" | fzf \
                --header="Contexte actuel: $(_kube_get_alias "${current:-aucun}")" \
                --prompt="Switch > " \
                --preview="kubectl config view --minify --context={1} 2>/dev/null | head -20" \
                --preview-window=right:40%)
            [[ -z "$selected" ]] && return 0
            # Extraire le premier mot (alias ou contexte)
            target="${selected%% *}"
        else
            _ui_msg_info "Contextes disponibles:"
            local -a ctx_list=()
            local i=1
            while IFS= read -r line; do
                [[ -z "$line" ]] && continue
                ctx_list+=("${line%% *}")
                local alias_name="${line%% *}"
                if [[ "$alias_name" == "$(_kube_get_alias "$current")" ]]; then
                    printf "  ${_ui_bold}%d)${_ui_nc} ${_ui_green}%s${_ui_nc} (actuel)\n" $i "$line"
                else
                    printf "  ${_ui_bold}%d)${_ui_nc} %s\n" $i "$line"
                fi
                ((i++))
            done < <(echo -e "$display_list")
            echo ""
            echo -n "Numero ou alias: "
            local choice
            read choice
            if [[ "$choice" =~ ^[0-9]+$ ]]; then
                target="${ctx_list[$choice]}"
            else
                target="$choice"
            fi
            [[ -z "$target" ]] && return 0
        fi
    fi

    # Resoudre l'alias si c'en est un
    local resolved=$(_kube_resolve_alias "$target")

    _kube_use_private || return 1
    if kubectl config use-context "$resolved" &>/dev/null; then
        local ns display_name
        ns=$(kubectl config view --minify --output 'jsonpath={..namespace}' 2>/dev/null)
        display_name=$(_kube_get_alias "$resolved")
        if [[ "$display_name" != "$resolved" ]]; then
            _ui_msg_ok "Contexte: ${_ui_bold}$display_name${_ui_nc} ${_ui_dim}($resolved, ns: ${ns:-default})${_ui_nc}"
        else
            _ui_msg_ok "Contexte: ${_ui_bold}$resolved${_ui_nc} ${_ui_dim}(ns: ${ns:-default})${_ui_nc}"
        fi
    else
        _ui_msg_fail "Contexte '$target' introuvable"
        return 1
    fi
}

# Switch de contexte
# Usage: kctx [context-ou-alias]  — interactif sans argument
kctx() {
    if [[ -n "${1:-}" ]]; then
        kube_switch "$1" || return $?
    else
        kube_switch || return $?
    fi
}

# Switch rapide de namespace
# Usage: kube_ns [namespace]  — interactif sans argument
kube_ns() {
    _kube_check_deps || return 1

    local target="$1"

    if [[ -z "$target" ]]; then
        local namespaces
        namespaces=$(kubectl get namespaces -o jsonpath='{.items[*].metadata.name}' 2>/dev/null | tr ' ' '\n' | sort)
        if [[ -z "$namespaces" ]]; then
            _ui_msg_fail "Impossible de lister les namespaces"
            return 1
        fi

        local current
        current=$(kubectl config view --minify --output 'jsonpath={..namespace}' 2>/dev/null)
        current="${current:-default}"

        if command -v fzf &>/dev/null; then
            target=$(echo "$namespaces" | fzf \
                --header="Namespace actuel: $current" \
                --prompt="Namespace > ")
            [[ -z "$target" ]] && return 0
        else
            _ui_msg_info "Namespaces disponibles:"
            local i=1
            while IFS= read -r ns; do
                if [[ "$ns" == "$current" ]]; then
                    printf "  ${_ui_bold}%d)${_ui_nc} ${_ui_green}%s${_ui_nc} (actuel)\n" $i "$ns"
                else
                    printf "  ${_ui_bold}%d)${_ui_nc} %s\n" $i "$ns"
                fi
                ((i++))
            done <<< "$namespaces"
            echo ""
            echo -n "Numero: "
            local choice
            read choice
            [[ "$choice" =~ ^[0-9]+$ ]] && target=$(echo "$namespaces" | sed -n "${choice}p")
            [[ -z "$target" ]] && return 0
        fi
    fi

    _kube_use_private || return 1
    if kubectl config set-context --current --namespace="$target" &>/dev/null; then
        _ui_msg_ok "Namespace: ${_ui_bold}$target${_ui_nc}"
    else
        _ui_msg_fail "Erreur lors du changement de namespace"
        return 1
    fi
}

# Switch de namespace
# Usage: kns [namespace]  — interactif sans argument
kns() {
    if [[ -n "${1:-}" ]]; then
        kube_ns "$1" || return $?
    else
        kube_ns || return $?
    fi
}

# Ouvre la TUI Kubernetes (ZANVIL_KUBE_TUI : sofka par defaut, ou k9s) sur un contexte
# (avec resolution d'alias). Les deux acceptent --context/--namespace/--all-namespaces.
# Usage: k [--write] [context] [namespace]
#   k              → contexte courant
#   k app-dev      → app-dev, namespace courant
#   k app-dev web  → app-dev, namespace web
#   k app-dev all  → app-dev, tous les namespaces
k() {
    # --write anywhere: explicit write access on a protected context
    local write=false
    (( ${@[(I)--write]} )) && write=true
    set -- "${(@)@:#--write}"
    local tui="${ZANVIL_KUBE_TUI:-sofka}"
    if ! command -v "$tui" &>/dev/null; then
        # L'autre outil s'il est la, plutot qu'un echec
        local other=k9s; [[ "$tui" == k9s ]] && other=sofka
        if ! command -v "$other" &>/dev/null; then
            _ui_msg_fail "$tui n'est pas installe"
            return 1
        fi
        tui="$other"
    fi

    local tui_args=()

    # Premier argument : contexte (optionnel).
    if [[ -n "$1" ]]; then
        local resolved=$(_kube_resolve_alias "$1")
        tui_args+=(--context "$resolved")
        shift
    fi

    # Second argument : namespace (optionnel)
    if [[ -n "$1" ]]; then
        if [[ "$1" == "all" ]]; then
            tui_args+=(--all-namespaces)
        else
            tui_args+=(--namespace "$1")
        fi
    fi

    # Protected context (same rule as the kubectl guard): read-only unless k --write is confirmed
    local ctx
    ctx=$(_kube_guard_context "${tui_args[@]}")
    if _kube_guard_protected "$ctx"; then
        if $write; then
            _kube_guard_confirm "$ctx" "k --write" || return 1
            tui_args+=(--write)
        else
            tui_args+=(--readonly)
            print -r -- "${_ui_dim}Read-only on $ctx (k --write for write access)${_ui_nc}" >&2
        fi
    fi

    "$tui" "${tui_args[@]}"
}

# Choisit la TUI ouverte par `k` (sofka ou k9s) et l'ecrit dans config.zsh.
# Sans argument : affiche le choix courant.
kube_tui() {
    if [[ -z "$1" ]]; then
        _ui_msg_info "TUI Kubernetes : ${ZANVIL_KUBE_TUI:-sofka}"
        return 0
    fi
    if [[ "$1" != sofka && "$1" != k9s ]]; then
        _ui_msg_fail "Usage : kube_tui [sofka|k9s]"
        return 1
    fi
    command -v "$1" &>/dev/null || _ui_msg_warn "$1 n'est pas installe (brew install $1)"
    local cfg="$ZANVIL_DIR/config.zsh" lines=()
    [[ -f "$cfg" ]] && lines=("${(@f)$(<"$cfg")}")
    lines=("${(@)lines:#ZANVIL_KUBE_TUI=*}" "ZANVIL_KUBE_TUI=$1")
    print -rl -- "${lines[@]}" > "$cfg" || return 1
    export ZANVIL_KUBE_TUI="$1"
    _ui_msg_ok "k ouvre maintenant $1"
}

# Deploie la config k9s depuis le repo (~/.config/k9s/hotkeys.yaml).
# Appliquer le skin courant si un theme est actif.
kube_k9s_setup() {
    if ! command -v k9s &>/dev/null; then
        _ui_msg_fail "k9s n'est pas installe"
        return 1
    fi

    # `_k9s_config_dir` est definie dans core/commands/theme.zsh, pas ici. La dependance
    # est implicite : le loader charge core/ avant modules/, donc elle existe toujours a
    # l execution — mais rien dans ce fichier ne le dit, et un cas qui source ce module
    # seul echoue avec « command not found ». Ecrit plutot que deplace : la fonction rend
    # un chemin que le theme et le module ont tous deux besoin de connaitre, et la sortir
    # dans un troisieme fichier pour une question de rangement couterait plus que ces
    # trois lignes.
    local k9s_dir
    k9s_dir=$(_k9s_config_dir)
    mkdir -p "$k9s_dir/skins"

    # Creer le dossier plugins Homebrew pour eviter l'erreur XDG sur macOS ARM
    if [[ -d /opt/homebrew/share ]]; then
        mkdir -p "/opt/homebrew/share/k9s/plugins"
    fi

    _ui_header "k9s Setup"

    # Deployer hotkeys
    local hotkeys_src="$ZANVIL_DIR/config/k9s/hotkeys.yaml"
    # Un lien (Stow) appartient au depot dotfiles : cp ecrirait a travers
    if [[ -L "$k9s_dir/hotkeys.yaml" ]]; then
        _ui_msg_info "hotkeys.yaml est un lien (dotfiles), rien deploye"
    elif [[ -f "$hotkeys_src" ]]; then
        cp "$hotkeys_src" "$k9s_dir/hotkeys.yaml"
        _ui_msg_ok "hotkeys.yaml deploye"
    else
        _ui_msg_warn "config/k9s/hotkeys.yaml absent dans $ZANVIL_DIR"
    fi

    # Deployer plugins — $ZANVIL_DIR est resolu a la copie : k9s tente de
    # substituer lui-meme les $VAR et n'a pas ZANVIL_DIR dans son environnement
    # (warning "No k9s environment matching key" + chemin vide si la var change).
    # Depose dans plugins/zanvil.yaml, et NON dans plugins.yaml.
    #
    # L ancienne version ecrasait `$k9s_dir/plugins.yaml`, sans sauvegarde ni
    # avertissement : quiconque avait ses propres plugins k9s les perdait au premier
    # `kube_k9s_setup`. Le defaut a ete trouve en construisant l installateur autonome
    # du plugin de logs, qui a du resoudre le meme probleme.
    #
    # k9s lit `plugins.yaml` ET `plugins/*.yaml`. Le second format porte ses entrees A LA
    # RACINE, sans la cle `plugins:` — verifie en deposant une sonde et en lisant le
    # journal de k9s, qui refusait le fichier avec « Additional property plugins is not
    # allowed ». D ou le retrait de la premiere ligne utile et la desindentation de deux
    # espaces.
    local plugins_src="$ZANVIL_DIR/config/k9s/plugins.yaml"
    if [[ -L "$k9s_dir/plugins/zanvil.yaml" ]]; then
        _ui_msg_info "plugins/zanvil.yaml est un lien (dotfiles), rien deploye"
    elif [[ -f "$plugins_src" ]]; then
        mkdir -p "$k9s_dir/plugins"
        # Trois passes, dans cet ordre : substituer $ZANVIL_DIR comme avant, retirer la
        # ligne `plugins:` seule, puis desindenter ce qu elle contenait. Les commentaires
        # de tete sont conserves — ils expliquent la syntaxe a qui ouvre le fichier.
        sed -e "s|\$ZANVIL_DIR|$ZANVIL_DIR|g" \
            -e '/^plugins:[[:space:]]*$/d' \
            -e 's/^  //' \
            "$plugins_src" > "$k9s_dir/plugins/zanvil.yaml"
        _ui_msg_ok "plugins/zanvil.yaml deploye"
        # Un plugins.yaml deja present n est pas touche, mais il peut revendiquer les
        # memes raccourcis : k9s charge les deux et l un gagne sans le dire.
        if [[ -f "$k9s_dir/plugins.yaml" ]]; then
            _ui_msg_warn "plugins.yaml existe et n a pas ete modifie — verifiez les doublons de raccourcis"
        fi
    else
        _ui_msg_warn "config/k9s/plugins.yaml absent dans $ZANVIL_DIR"
    fi

    # Appliquer le skin du theme actif
    local current_theme=""
    [[ -f "$ZANVIL_DIR/.current_theme" ]] && current_theme=$(<"$ZANVIL_DIR/.current_theme")
    if [[ -n "$current_theme" ]]; then
        _zanvil_theme_tool_k9s "$current_theme"
        _ui_msg_ok "skin '$current_theme' applique"
    else
        _ui_msg_warn "Aucun theme actif — lancez 'zanvil-theme <nom>' pour appliquer un skin"
    fi

    _ui_separator
    _ui_msg_info "Config k9s dans $k9s_dir"
}


kube_help() {
    cat << 'EOF'
Kube Config Manager - Commandes disponibles:

  kube_init        Initialise l'environnement, dechiffre les configs sops
  kube_select      Selecteur interactif (fzf) pour choisir les configs
  kube_switch      Switch de contexte Kubernetes (interactif)
  kube_ns          Switch de namespace (interactif)
  k [ctx] [ns]     Ouvre sofka ou k9s (supporte les alias, "all" pour tous ns)
                   read-only on a protected context, k --write to confirm write access
  kube_tui [outil] Choisit la TUI de k : sofka (defaut) ou k9s
  k9s: Shift-L     Logs formatés (logback) dans less
  k9s: Ctrl-L      Logs interactifs (fzf) — filtrer, copier, Ctrl-R recharge
  klog [pod] [ctn] Logs d'un pod (selection fzf) — JSON brut, --follow, --previous, --tail N, -n ns
  kube_k9s_setup   Deploie hotkeys + skin k9s depuis le repo
  kube_status      Affiche les configs actuellement chargees
  kube_list        Liste toutes les configs disponibles
  kube_add         Ajoute une config a KUBECONFIG
  kube_reset       Remet uniquement la config minimale
  kube_encrypt     Chiffre une config avec sops/age pour Git

Azure AKS:
  kube_azure        Recupere les credentials d'un cluster Azure (interactif)
  kube_azure_list   Liste les clusters Azure disponibles
  kube_azure_status Affiche le compte Azure connecte

AWS EKS:
  kube_aws          Recupere les credentials d'un cluster EKS (interactif)
  kube_aws_list     Liste les clusters EKS disponibles

GCP GKE:
  kube_gcp          Recupere les credentials d'un cluster GKE (interactif)
  kube_gcp_list     Liste les clusters GKE disponibles

Emplacements:
  Config minimale : ~/.kube/config.minimal.yml
  Configs add.    : ~/.kube/configs.d/
  Fichiers sops   : ~/.zanvil/kube/
EOF
}

# ==============================================================================
# Initialisation automatique au chargement
# ==============================================================================
# Restaure la selection sauvegardee ou charge la config minimale par defaut
if [[ -z "$KUBECONFIG" ]]; then
    if ! _kube_restore_selection; then
        # Fallback sur la config minimale si pas de selection sauvegardee
        if [[ -f "$KUBE_MINIMAL_CONFIG" ]]; then
            export KUBECONFIG="$KUBE_MINIMAL_CONFIG"
        fi
    fi
fi
