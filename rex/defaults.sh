#!/usr/bin/env sh
#
# Rex for Mac のアプリ設定（Settings 画面の項目）を適用する。
# フォントやテーマは init.lua では設定できず ~/Library/Preferences/com.superlogical.rex.plist に入るため、
# plist ごとではなく利用者が選ぶ項目だけをここに書く（plist には直近のセッションや通知履歴などの状態も混ざるため）。
# Rex.app を終了してから実行する。

DOMAIN=com.superlogical.rex

# Terminal
defaults write $DOMAIN Workspace.terminalFontName -string "Moralerspace Argon HWNF"
defaults write $DOMAIN Workspace.terminalFontPointSize -float 14

# Appearance
defaults write $DOMAIN Workspace.interfaceStyle -string useTheme
defaults write $DOMAIN Workspace.darkThemeID -string merino-dark
defaults write $DOMAIN Workspace.lightThemeID -string merino-light

# Panes
defaults write $DOMAIN Workspace.paneDensity -string comfortable
defaults write $DOMAIN Workspace.paneHeaderVisibility -string always
defaults write $DOMAIN Workspace.showsPaneHeaders -bool true
defaults write $DOMAIN Workspace.inactivePaneFadeMode -string both
defaults write $DOMAIN Workspace.usesStandardInactiveWindowPaneStyles -bool true

# Tabs / Sidebar
defaults write $DOMAIN Workspace.tabStyle -string vertical
defaults write $DOMAIN Workspace.tabBarEdge -string top
defaults write $DOMAIN Workspace.tabIconTintMode -string off
defaults write $DOMAIN Workspace.tabsFillAvailableSpace -bool false
defaults write $DOMAIN Workspace.sidebarPosition -string left
defaults write $DOMAIN Workspace.sidebarShowsNavigation -bool false
defaults write $DOMAIN Workspace.activityGrouping -string priority

# Agents（gwta が付けたセッション名をエージェントに上書きさせない）
defaults write $DOMAIN rex.agents.names-sessions -bool false

# Server
defaults write $DOMAIN rex.server.automatic-restart-enabled -bool true
