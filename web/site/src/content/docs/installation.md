---
title: Installation
description: Installer zanvil (zanvil) sur macOS et Linux
---

## Prérequis

- macOS ou Linux (Debian/Ubuntu/Fedora)
- `git` et `curl`
- Accès sudo (pour l'installation des dépendances)
- Rust toolchain (pour le CLI optionnel)

## Installation rapide

```bash
# Cloner le repo
git clone git@github.com:Dr0drigues/zanvil.git ~/.zanvil

# Lancer l'installation
cd ~/.zanvil
./install.sh
```

## Options d'installation

### Mode interactif (défaut)

```bash
./install.sh
```

L'installation vous guide et permet de choisir :
- Les modules à activer
- Le thème Starship
- Le profil (`pro` ou `perso`) et le dépôt dotfiles

### Mode automatique

```bash
./install.sh --default
```

Installe tout avec les paramètres par défaut.

### Profil et dépôt dotfiles

```bash
./install.sh --profile pro --dotfiles git@github.com:<toi>/dotfiles.git
```

- `--profile pro|perso` : profil de la machine. Sans option, le script le demande ; avec `--default`, il reprend le profil déjà écrit dans `config.zsh`, sinon `perso`. Une relance reprend le profil, le dépôt et le dossier déjà écrits dans `config.zsh`. Le profil `perso` désactive par défaut les modules GitLab, Docker et Kube. `pro` écrit `ZANVIL_WORK_DETECTED=true` dans `config.zsh`, `perso` écrit `false`.
- `--dotfiles <url>` : dépôt dotfiles à cloner dans `~/.dotfiles` (ou mis à jour s'il existe déjà). Option absente : le script reprend le dépôt déjà écrit dans `config.zsh` (en mode interactif, il le propose par défaut) ; sans dépôt enregistré, pas de dépôt.

Le clone se fait en SSH : une clé SSH autorisée sur le dépôt est un prérequis. L'accès est vérifié dès que l'URL est connue. S'il échoue, l'installation le signale et continue sans les dotfiles. L'URL reste enregistrée : une fois l'accès réglé, `zanvil-dotfiles apply` clone le dépôt.

Une fois cloné, le script lance `zanvil-dotfiles install` (Brewfiles) puis `zanvil-dotfiles link` (liens Stow). Le dépôt est attendu ainsi :

```
dotfiles/
├── brew/
│   ├── common.Brewfile
│   ├── pro.Brewfile
│   └── perso.Brewfile
├── macos.sh       # facultatif : réglages macOS (defaults write…)
└── stow/
    ├── common/    # fichiers reproduits sous $HOME
    ├── pro/
    └── perso/
```

Les paquets de zanvil lui-même sont dans `brew/base.Brewfile` (dans zanvil). Les trois couches (base, `common`, profil) sont fusionnées à l'installation.

Sur macOS, si le dépôt contient un `macos.sh`, `zanvil-dotfiles install` le lance avec `sh` une fois les paquets installés. Le script doit pouvoir être relancé sans effet de bord. S'il échoue, un avertissement s'affiche, mais l'installation reste réussie.

## Ce que fait le script

1. **Détecte le système** (macOS/Debian/Fedora)
2. **Installe Homebrew** (macOS uniquement, si absent)
3. **Installe les dépendances** :
   - Outils de base : `git`, `curl`, `zsh`, `jq`, `tmux`
   - Outils modernes : `eza`, `starship`, `zoxide`, `fzf`, `bat`
   - Chiffrement : `sops`, `age`
   - Kubernetes : `kubectl`, `helm`, `kubelogin`, `azure-cli`
4. **Installe mise** (remplace NVM et SDKMAN ; lit `.nvmrc` et `.sdkmanrc`)
5. **Configure `.zshrc`** pour sourcer `rc.zsh`
6. **Crée `config.zsh`** avec vos préférences
7. **Initialise `env.d/`** pour les variables dynamiques

## CLI Rust (zanvil)

Le CLI Rust est optionnel mais recommandé pour des performances optimales :

```bash
cd ~/.zanvil/cli
cargo build --release

# Le binaire est installé dans le PATH automatiquement
# Ou copier manuellement :
cp target/release/zanvil ~/.local/bin/
```

Le CLI fournit les commandes : `theme`, `doctor`, `audit`, `context`, `modules`.

Les thèmes générés vivent désormais dans `~/.config/zanvil/theme/` : un binaire compilé avant ce changement est obsolète. `zanvil-theme` le détecte et demande de le reconstruire (`cargo build --release`).

```bash
# Vérifier l'installation du CLI
zanvil --version
```

Au démarrage d'un shell interactif, zanvil compare la version du `zanvil` trouvé dans le PATH à
`$ZANVIL_VERSION` et affiche une ligne d'avertissement si elles diffèrent (binaire obsolète, ou
copie de `~/.cargo/bin` qui masque celle de `~/.local/bin`), avec la commande de reconstruction.
`zanvil --version` n'est relancé que si le binaire change (chemin ou date) ; le résultat est
gardé dans `~/.cache/zanvil/`.

## Configuration de env.d/

Le dossier `env.d/` permet de charger des variables d'environnement dynamiques :

```bash
# Créer le dossier (fait automatiquement par install.sh)
mkdir -p ~/.zanvil/env.d

# Ajouter des variables
echo 'export MY_VAR=value' > ~/.zanvil/env.d/custom.env

# Pour les secrets, utiliser sops
sops ~/.zanvil/env.d/secrets.env
```

## Post-installation

Après l'installation :

```bash
# Recharger le shell
source ~/.zshrc

# Vérifier l'installation
zanvil-doctor

# Lister les modules disponibles
zanvil-modules list

# Appliquer un thème
zanvil-theme list
zanvil-theme minimal
```

## Mise à jour

```bash
cd ~/.zanvil
git pull
ss  # Recharger
```

Pour mettre à jour le CLI Rust :

```bash
cd ~/.zanvil/cli
cargo build --release
```

L'auto-update est actif par défaut (voir la page Configuration) :

```zsh
ZANVIL_UPDATE_MODE="auto"
ZANVIL_UPDATE_FREQUENCY=1  # jours
```

## Désinstallation

```bash
~/.zanvil/uninstall.sh
```

Options :
- `--keep-dir` : Conserver le dossier
- `--keep-secrets` : Conserver `~/.secrets`
- `--force` : Sans confirmation
