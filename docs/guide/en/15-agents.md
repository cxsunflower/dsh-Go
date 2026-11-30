# Subagents and agent teams

When there's a lot to do, the AI can hand part of the work to subagents, or split it with several agents on a team. Both show up in the app: progress, tasks, and a tap to pick the conversation back up.

## Subagents

A subagent is a conversation the AI sends out from the current chat, with its own context and tools; the original chat is its parent. The chat header shows a **Subagents** capsule with how many were sent, and a dot on it breathes while any of them runs.

Tap the capsule for the list: a lineage tree, each row naming the task and its state; tap a row to open that conversation. Open it when none were sent and it says **No subagents sent**.

## Finding subagents

- The chat header capsule: the team when Agent Teams is on, otherwise the number of subagents sent.
- **Subagents** in All features: opens this chat's **Chat details** on the subagents tab.

<!-- nav: chatChats,catalogAllFeatures,catalogSubagents -->
`Chats › All features › Subagents`

<!-- nav: chatChats,catalogAllFeatures,catalogChatDetails -->
`Chats › All features › Chat details`

## Moving between a parent and its subagents

A subagent conversation is titled with the task its parent gave it; the top-left key is not the menu but a back key naming the parent conversation, and tapping it returns to the chat that sent the subagent. A subagent conversation shows no model chip; its model follows the parent chat's settings.

## Agent teams

A team lets several agents in one lead chat share the work: they share a task board that records who does what and how far along it is.

<!-- nav: chatChats,catalogAllFeatures,catalogAgentTeam -->
`Chats › All features › Agent team`

[Open](dshgo://open/agent-team)

The page has three tabs, **Members**, **Tasks** and **Messages**:

- **Members**: each member and its state; the team's lead chat is marked **Owner**, the conversation you're in is marked **Current**. Tap a member to open their conversation.
- **Tasks**: grouped as **To do**, **In progress** and **Done**. Under a task are its owner, dependencies and ID; tap it for its state (**Ready to start**, **Waiting on dependencies**, **In progress**, **Completed**), its **Dependencies** and **Write scopes**, with **Overlapping write scopes** flagged when two collide.
- **Messages**: what members send each other, labelled with who sent it to whom; tap one for the full text. With no messages yet there's an empty state, and when some members' messages couldn't be read there's **Retry**.

## Turning the team on

The team is a capability of the host's engine and has to be turned on. When the host supports it but it's off, the page says **Agent team is off** and offers **Turn on team**; on a host without the capability it says **No agent team on this host**. It can't be turned on in safe mode.

With no chat open the page asks you to **Open a chat first**; when the team can't be read it says **Couldn’t load the team** and offers **Retry**.

The AI forms the team in a chat: ask it to put a team together and it assigns work on the task board. Once there are members, come back here to see who is doing what.

## Talking to one agent

Open the agent picker from **New chat** in the sidebar or the new-chat button at the top right of the native chat. Choose DSH for a native chat. With Claude Code, Codex or Antigravity, your first message goes directly to the selected CLI. The current host determines which agents and models are available. While the list loads, you can wait or choose DSH. Dismissing the picker keeps your current conversation open.

Open Agents in Settings to manage the vendor CLIs detected on the current host. When supported, you can enable each CLI, set a default agent, choose touch chat or the original terminal, and see the available permission modes and launch command. Terminal-only CLIs open in the terminal.

You can also save a named launch profile. For example, create a DSH profile called Code review, select a model and agent preset available on your host, and choose the profile from New chat.

The picker also lists CLIs the host has yet to detect. On supported hosts, select a vendor in Agents settings or in the picker and tap **Install CLI**. For a copy installed by dsh-Go, open the vendor’s action menu and choose **Manage CLI** to update or uninstall it. Updates and removals require its running terminals to be closed. The app preserves sign-in and conversation history. If you installed the CLI another way, use its original installer or package manager on the host, then recheck. You can save a CLI profile before installation. Each host has its own profiles.

Switch conversations from the sidebar. Unsent drafts show a preview of the first nonblank line. For drafts created from a named profile, the preview appears below the profile name. Tap a draft to continue editing it, or open **History** to search conversations by agent, working directory or keyword. In an external agent conversation, switch between touch chat and the original terminal to read messages or operate the CLI's interactive menus. The host must keep running to reattach to the original terminal process.

You can close the setup sheet while a CLI is installing, updating, or uninstalling. While the app is running, reopen the same vendor on the same host to see the operation in progress.

Tap Copy under an external agent’s reply to copy the full Markdown, including lists and code blocks. To select a passage, open More and choose Select text. These actions also work on assistant replies in collaboration tasks.

The first time you open an external chat or a member transcript, it shows the latest messages. Stay at the bottom to follow new output, or scroll up to keep your place. Tap the jump-to-bottom button to catch up. Switching to another conversation and back in the app restores your reading position. Tap a tool call or result summary to expand its contents. Errors show their reason immediately.

Use Search chats at the top of the sidebar. In the search page, DSH searches native chat titles and messages. Switch to History to find conversations from all agents using the same keyword.

Choose **Projects** in the sidebar and expand a workspace to see its conversations and drafts. When the host identifies a lead, its collaboration tasks appear under that conversation. The chat menu and sidebar bell count each conversation on the host that needs your input or has unread updates once. The pending and unread filters count conversations in the current workspace. Tap the bell to view **Activity**, then tap it again to return. Opening the list preserves unread status. Opening a conversation marks it as read. If a refresh fails, you can retry from Activity.

When Codex CLI provides a public reasoning summary, tap the collapsed **Thinking** row in the touch transcript to read it.

Tap **Reload conversation** at the top right of a standalone conversation or collaboration member page. Browsing a historic transcript rereads the messages. In a standalone conversation, terminal mode or a running CLI restarts the CLI and restores the same conversation. A collaboration member’s terminal view reconnects to the same terminal session. If another client controls it, use the separate **Take over** action.

On Android, the local engine makes CLIs installed through Settings available on the command search path for plugins. The updated engine restores command entries for existing installs on startup. Reopen Magpie on the same engine and refresh its agent list to detect Claude Code and other installed CLIs.

## Managing conversations

Long-press a conversation in the sidebar, or open **More** in the upper right of an external agent’s touch chat or CLI, and choose **Rename**. The new name also appears in History, search, Projects and Activity. You can name a draft before sending its first message.

On a host that supports conversation management, you can pin a conversation or archive a finished one. To restore an external agent conversation, open **History**, select **Archived**, then choose **Restore conversation** from the conversation menu. Folder membership is saved on this device. Use multi-select in the open list to organize DSH and external agent conversations together. Closing a conversation leaves its saved history available. Permanent deletion requires confirmation.

## Working with different agents

Open the collaboration board on the Agent team page when your host offers it. Give the lead a goal to break down, or create a task yourself and choose its owner. The list shows the agents this host can launch, including DSH and available installations of Codex, Antigravity and Claude Code. External CLIs use the development host's sign-in and working directory.

For example, assign an interface change to one member and a review to another. Enable writing for the first task and select it as the source worktree for the review. Each Git write task has its own worktree, so the reviewer can inspect uncommitted changes. Mark the first task complete to release its dependents. Write tasks in ordinary folders run in sequence.

Use the orchestration view on the board to see task order and dependencies. When you filter by agent, stage numbers still reflect the whole graph, and cards show the names of prerequisite tasks. New results from DSH subagents and external workers appear as summary cards in the lead's original conversation. Tap **Copy report** to copy the full redacted report, even when the card is collapsed. When you reopen the conversation, you can still read the summaries and use the cards to open the subagent chat or view the external task output.

Open workspace cleanup on the collaboration board to preview and select task worktrees for removal. The host rechecks whether a task is active, whether another task is using the worktree, and whether it contains local changes. You can still read conversation history and task results after cleanup. Use GitHub work to link an issue or pull request to a workspace, open the link, or start a chat with the reference.

Open an external member's task to switch between touch chat and the original terminal. Touch chat displays messages and tool names in the dsh-Go theme. The original terminal keeps the CLI's colors and interactive menus. Both views control the same running process. Switch to the terminal to answer a CLI confirmation. If the phone disconnects, reopen the same task to reattach to the terminal still running on the host.

## Subagent settings

<!-- nav: commonSettings,engineSettingsTitle,engineSubagentTitle -->
`Settings › Engine parameters › Subagent`

- **Limits**: how many levels of delegation deep it may go, and how many subagents may run at once.
- **Model selection**: when on, restricts which models a subagent may use; **Keep at least one model**. With no models yet, **Add provider** first.

## Things to know

- Whether a team can be turned on depends on the current host's engine; safe mode doesn't allow it.
- A subagent belongs to the chat that sent it: deleting the parent chat deletes its subagent conversations too.
- Subagents and teams get their data from the current host; with no connection the team page only shows the offline notice.
