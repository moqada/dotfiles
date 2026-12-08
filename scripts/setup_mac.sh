#!/usr/bin/env sh

BASE_DIR=$(cd $(dirname $(dirname $0)); pwd)

# dotfiles
$BASE_DIR/scripts/setup.sh

# Karabiner Elements
[ -d $HOME/.config/karabiner ] && echo "exist $HOME/.config/karabiner" \
    || ln -s $BASE_DIR/karabiner $HOME/.config/karabiner

# Rex（~/.config/rex には Rex やエージェントが作るファイルも置かれるので init.lua だけリンクする）
mkdir -p $HOME/.config/rex
ln -sfn $BASE_DIR/rex/init.lua $HOME/.config/rex/init.lua
sh $BASE_DIR/rex/defaults.sh

# crit（共有を無効にしているので crit が設定ファイルに書き込むことはなく、リンクのままでよい）
# 0.24.0 時点では ~/.config/crit/config.json を読まないため、従来の場所にリンクする
ln -sfn $BASE_DIR/crit/config.json $HOME/.crit.config.json

# Xcode
xcode-select -p &>/dev/null || xcode-select --install

# Homebrew
command -v brew &>/dev/null \
    || /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
eval "$(/opt/homebrew/bin/brew shellenv)"
brew bundle --file=$BASE_DIR/Brewfile

# Git (for Homebrew)
CONTRIB_PATH=/opt/homebrew/share/git-core/contrib
chmod +x $CONTRIB_PATH/diff-highlight/diff-highlight
ln -s $CONTRIB_PATH/diff-highlight/diff-highlight /opt/homebrew/bin/diff-highlight
