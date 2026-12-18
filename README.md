# Golem

個人助理。核心用 Gleam 寫，功能是跑在 WASM 裡的 plugin。規格見「Golem 規格 v2：核心、primitive 與 plugin」。

目前完成第一版實作順序的**第 1 步：事件紀錄、核心迴圈和 WASM 的執行**，和**第 2 步：RunAgent、Infer 和對話 plugin**。

## 資料夾

| 路徑 | 內容 |
|---|---|
| `core/` | Gleam 的核心 |
| `sdk/` | Rust 的 plugin SDK（`golem_sdk`） |
| `plugins/conversation/` | 對話 plugin。核心 repo 裡的這一份就是「當底」的那一份 |
| `plugins/echo/` | 測試 plugin，用來走過核心迴圈的每一條路 |
| `plugins/homework/` | 規格裡的例子 |
| `schema/` | JSON 格式的唯一定義和範例檔。Gleam 和 Rust 都用它跑測試 |
| `nix/sandbox.nix` | 沙盒的 NixOS module：專用的 OS 使用者、nftables、sudo 規則 |

## 開始

```sh
nix develop            # 或 direnv allow
mix local.hex --force  # 只要做一次：Gleam 用 mix 編 Wasmex
cargo build --release --target wasm32-unknown-unknown
cargo test
cd core && gleam test
```

試用：

```sh
cd core
gleam run -- dev --db golem.db ../plugins/echo ../plugins/homework
```

打的每一行都是主對話裡的一則 `UserMessage`。沒有裝對話 plugin 時，`dev` 會從 `../plugins/conversation` 裝上當底的那一份，所以每一行都會開一輪 `claude -p`，回覆即時印出來。核心的設定用 `--config golem.toml`，格式寫在 `core/src/golem/config.gleam` 的開頭；設了 `[http]` 就會開 `POST /share`。`echo` 的特殊指令：

| 打的字 | echo 做什麼 |
|---|---|
| 任何字 | `Tell` 回來，再 `Emit` `echo.heard` |
| `/timer 2026-12-18T09:00:00Z` | `SetTimer` |
| `/query 2027-01-01T00:00:00Z` | `Query` `homework.due_soon` |
| `/forbidden` | `UseTool gmail.send`，宣告沒寫，整批被拒 |
| `/panic`、`/loop`、`/many` | trap、fuel 用完、超過 32 個 `Command` |
| `/infer <問題>` | `Infer`，要求回覆符合 `{"answer": string}` |
| `/peek <事件>` | `Infer` 讀那個事件；不是送給 echo 的會被拒絕 |

Shell 裡還有 `:log`、`:trace <command id>`、`:replay <plugin>`、`:plugins`。不開 shell 時也能用：`gleam run -- log`、`trace`、`replay`、`plugins`。

## 第 1 步做了什麼

- **事件紀錄**：一個 SQLite 檔，WAL 模式。`log` 只往後加，記 `EventReceived`、`UpdateRan`、`GateDecided`、`CommandExecuted`、`PluginChanged`。事件的 id 就是它在 `log` 的序號。
- **核心迴圈**：每個 plugin 一個 BEAM process，照序號一次處理一個事件。新的狀態和這批 `Command` 在同一筆交易裡寫入。
- **WASM**：Wasmex 跑在核心的 BEAM 裡。沒有匯入的模組才能載入；每次呼叫一個新的 store 和實例；fuel 和 64 MiB 記憶體上限；模組依 hash 快取。
- **檢查**：格式、狀態 1 MiB、最多 32 個 `Command`、每個都要在宣告裡。一個不合格，整批不執行，狀態不變。
- **閘門**：第 1 條規則（宣告）和第 2 條（`External` 一律問）。第 3 條在第 3 步接上工具伺服器後才完整。
- **系統內的 `Command`**：`Tell`、`SetTimer`、`Emit`、`Query` 能用。其他的回傳 `CommandDone` 錯誤，寫明第幾步才有。
- **重啟**：還沒過閘門的重做；過了閘門沒做完的，`ReadOnly` 和 `Reversible` 重做，其他的標成「不確定」並通知；沒處理的事件補送；錯過的計時器補發。
- **追蹤和重播**：`trace` 從一個 `Command` 走回起點，`replay` 從最新的快照重跑 `update`，比對紀錄。

## 第 2 步做了什麼

- **Infer**：一次 `claude -p`，沒有工具、沒有 session，用 `--output-format json`。有 `output` 時加 `--json-schema`，核心自己再檢查一次（`json_schema.gleam`，只檢查 type、properties、required、additionalProperties: false、items、enum）。
- **RunAgent**（ClaudeCode、Sandbox）：在自己的 process 裡跑，不擋核心迴圈。讀 `stream-json`：文字片段即時送到 `stream_to` 的對話；每一步（init、assistant、tool_result、result）記成 `AgentStep`。
- **Context**：核心從事件紀錄組出來，順序固定：核心的前言和 Instruction 放 system prompt；記憶、歷史、這一輪的輸入放第一則訊息。每一段標上來源（`ByUser`、`SharedByUser`、`ByAssistant`、`ToldBy:<plugin>`、`Event:<種類>`），紀錄只存每段的位置和 hash。
- **Session 是快取**：`sessions` 表記 session 名字對應的後端 session id、標記和送到哪裡。Session 還在就 `--resume`，只送新的東西；後端找不到 session（`resume_target_not_found`）就從紀錄重建整份 context，開新的 session。同一個 session 一次只跑一輪，後面的排隊。
- **一輪的標記**：開始時從 context 算，加上 session 存的；只會打開。`History` 是主對話、或有 `Memory` 就是「私人」；分享進來的內容、FeedItem、會打開「不可信」的工具結果就是「不可信」。記在第一筆 `AgentStep`。
- **對話 plugin**：`UserMessage` → `RunAgent`；`CommandDone` → 記下這一輪，失敗時用 `Tell` 說。狀態只存事件和 Command 的 id。
- **分享**：`UserMessage` 多了 `shared`（`title`、`text`、`url`）。`POST /share` 收表單，`note` 是使用者打的那一句。
- **重啟**：跑到一半的 `RunAgent` 和 `Infer` 不重跑，回傳 `CommandDone` 錯誤「interrupted」。
- **後端的隔離**：見下面。`nix/sandbox.nix` 寫好了，但只做過 eval，沒有在 NixOS 上跑過。

用真的 `claude` 跑過（2026-12-18，Claude Code 2.1.341）：兩輪的主對話（第二輪接續 session，答得出第一輪的內容）、一次有 schema 的 `Infer`、`POST /share`（後端用測試的假程式）。核心的測試用 `core/test/fake_claude.sh`，不會呼叫模型。

## 我自己決定、規格沒寫清楚的地方

請看過，不對就改。

1. **宣告多了幾個欄位**：`uses.ask`、`uses.infer`、`uses.emits`、`subscribes.topics`、`subscribes.feeds`。`uses.all_plugin_tools` 是對話 plugin 的特別權限。
2. **指定給某個 plugin 的事件一定送到**：`CommandDone`、`TimerFired`、`ToolCalled`、`UserAction` 不看 `subscribes.events`。`subscribes.events` 只管廣播的 `UserMessage`。
3. **`Command` 的 id 是 `<事件>/<plugin>/<順序>`**：規格只寫事件和順序，但同一個事件會給好幾個 plugin，所以加上 plugin。
4. **`query` 沒有時鐘**：它只拿到狀態。要「七天內到期」，時間由呼叫的一方放在參數裡（`homework.due_soon` 收 `before`）。
5. **計時器的事件 `origin` 是 `FromSystem`**，`cause` 指向設它的那個事件。所以到期提醒算主動訊息。
6. **卡片的格式先用 `{title, body, choices}`**，第 3 步做卡片時再定。
7. **plugin 現在由使用者直接載入**（`dev` 後面的資料夾）。第 4 步換成 propose、編譯、檢查、shadow、批准。
8. `log` 以外另有三張索引表：`event_targets`、`commands`、`timers`。它們都能從 `log` 重建，只是讓重啟和計時器簡單。

第 2 步：

9. **不用 `--bare`**：它完全不讀 OAuth 登入，就不能走訂閱額度。改用 `--safe-mode`（不載入 CLAUDE.md、skills、plugins、hooks、MCP，登入照常）加上 `--setting-sources ""`、`--strict-mcp-config`、`--disallowedTools mcp__*`。用一次真的執行確認過：模型收不到 CLAUDE.md、記憶和 hooks 的內容。**唯一漏進去的是帳號附帶的一段說明，帶著使用者的 email**；這是 Claude Code 自己加的，flag 關不掉。
10. **這台 macOS 上沒有真的沙盒**：後端和使用者用同一個 OS 使用者和 `~/.claude`（使用者選的），網路沒擋，環境變數也照傳。所以預設 `allow_shell = false`：後端只有 Read、Write、Edit、Glob、Grep，`--permission-mode acceptEdits`，Bash 會被拒絕。**但 `acceptEdits` 只限制寫入；Read、Glob、Grep 應該還能讀工作區外面的檔案**（例如家目錄裡的設定、`golem.db`），讀到的內容會留在 `AgentStep` 裡。要真的擋，要用 `nix/sandbox.nix` 的專用使用者當 `runner`。`nix/sandbox.nix` 開頭列了它還沒處理的地方：**名稱查詢經由 nscd 或 systemd-resolved 的 Unix socket 仍然能把資料帶出去**（要另外的 network namespace 才擋得住），所有 session 共用一個 OS 使用者。
11. **History 的 budget 單位是字元**，超過時丟掉最舊的。規格說超過的部分用 Infer 做摘要，**還沒做**，丟掉幾段記在 `AgentStep` 的 `dropped_history`。
12. **標記怎麼算**：每一段自己帶標記。主對話的訊息、`Memory`（第 5 步之前解析成空的，但仍然算）是「私人」；分享進來的內容、FeedItem 是「不可信」；工具的結果照核心的工具定義；**之前一輪的回覆和結果帶著那一輪的標記**。`Tell` 不帶標記，在歷史裡的 role 是 `notice`，不是 `assistant`。
13. **`RunAgent` 的 `tools` 先不給**：工具伺服器在第 3 步。現在記下要了哪些工具，後端只有自己的檔案工具。
14. **`CommandDone` 的值**：`RunAgent` 和 `Infer` 都回傳 `{"text", "output", "session"}`。寫在 `schema/README.md`。
15. **對話的歷史是一張索引表 `conversation_items`**：使用者的訊息、串流到這個對話的回覆、`Tell`。內容留在 `log`，表裡只有位置。
16. **當底的對話 plugin**：就是 `plugins/conversation`。`dev` 在沒有對話 plugin 時裝上它。退回到這一份在第 4 步做。
17. **`/share` 只聽 127.0.0.1，要 token**：從手機用要另外放在 HTTPS 的 reverse proxy 後面。PWA 和 `share_target` 的 manifest 還沒做（使用者決定這一步只做端點），所以手機上還沒實際分享過。
18. **`Codex`、`OnNode`、`Api`**：回傳 `CommandDone` 錯誤，寫明第幾步才有。
19. **`EventContent` 只能引用送給這個 plugin 的事件**，不然這個 Command 失敗。不然一個 plugin 可以用遞增的 id 讀到別人的事件。
20. **Session 屬於提出它的 plugin**：後端 session 用 `<plugin>/<名字>` 區分，名字只能用小寫字母、數字、`_`、`-`。工作區是 `<workspaces>/<plugin>/<名字>`。
21. **一輪的歷史停在它自己的輸入之前**，依「回應哪個事件」排序，所以排隊的訊息不會提早出現。跟這一輪的輸入一起來、所以被留下的項目（例如別的 plugin 對同一則訊息的 `Tell`），下一輪接續 session 時會補送（`sessions.sent_anchor`）。`sent_upto` 只在一輪成功時才存；失敗或被重啟打斷時，清掉後端 session，下一輪從紀錄重建。
22. **Prompt 檔放在 `<workspaces>.prompts`**，只有核心的使用者能開，檔名是隨機的。沙盒的使用者能寫工作區，不能讓核心寫到別的地方。
23. **一輪逾時或核心停止時**，先送 SIGTERM（sudo 會轉給它跑的程式）給程式和它的子程序，兩秒後再 SIGKILL。還沒做到的：只殺得到直接的子程序（孫程序和換了 parent 的會留下來，要改成整個 process group）；核心停止時不等程式真的結束。
24. **只有對話 plugin 能用 `stream_to`**：串流的回覆會顯示在對話裡，也會變成歷史裡助理說的話。別的 plugin 的 `RunAgent` 帶 `stream_to`，整批不執行。
25. **後端的對話紀錄存在使用者的 `~/.claude/projects/` 裡**（因為這台機器共用 `~/.claude`）：每個工作區一個資料夾，`claude --resume` 看得到。檢查過沒有產生 `memory/`。用 `nix/sandbox.nix` 的專用使用者時，紀錄留在它自己的設定目錄。

## 下一步

第 3 步：工具伺服器和閘門。Plugin 能提供工具給助理；`AskUser`、卡片和推播。
