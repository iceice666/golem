# Golem

個人助理。核心用 Gleam 寫，功能是跑在 WASM 裡的 plugin。規格見「Golem 規格 v2：核心、primitive 與 plugin」。

目前完成第一版實作順序的**第 1 步：事件紀錄、核心迴圈和 WASM 的執行**、**第 2 步：RunAgent、Infer 和對話 plugin**，和**第 3 步：工具伺服器和閘門**。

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

打的每一行都是主對話裡的一則 `UserMessage`。沒有裝對話 plugin 時，`dev` 會從 `../plugins/conversation` 裝上當底的那一份，所以每一行都會開一輪 `claude -p`，回覆即時印出來。核心的設定用 `--config golem.toml`，格式寫在 `core/src/golem/config.gleam` 的開頭；設了 `[http]` 就會開 `POST /share` 和卡片的網頁（`GET /`）；設了 `[push]` 就會推播到 ntfy；`[dev] test_tools = true` 打開測試用的核心工具。`echo` 的特殊指令：

| 打的字 | echo 做什麼 |
|---|---|
| 任何字 | `Tell` 回來，再 `Emit` `echo.heard` |
| `/timer 2026-12-18T09:00:00Z` | `SetTimer` |
| `/query 2027-01-01T00:00:00Z` | `Query` `homework.due_soon` |
| `/forbidden` | `UseTool gmail.send`，宣告沒寫，整批被拒 |
| `/panic`、`/loop`、`/many` | trap、fuel 用完、超過 32 個 `Command` |
| `/infer <問題>` | `Infer`，要求回覆符合 `{"answer": string}` |
| `/peek <事件>` | `Infer` 讀那個事件；不是送給 echo 的會被拒絕 |
| `/ask <問題>` | `AskUser`，選項是「好」和「不要」；回答會 `Tell` 回來 |
| `/send <收件人> <內容>` | `UseTool test.send`（`External`），閘門開卡片問你；要先打開 `test_tools` |

Shell 裡還有 `:cards`（在等你的卡片）、`:answer <卡片> <選項>`、`:held`（超過每日上限先留著的訊息）、`:log`、`:trace <command id>`、`:replay <plugin>`、`:plugins`。不開 shell 時也能用：`gleam run -- log`、`trace`、`replay`、`plugins`。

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

## 第 3 步做了什麼

- **工具伺服器**：核心裡一個 MCP server（Streamable HTTP，只回 JSON，不用 SSE），只聽 127.0.0.1，預設 port 8741（`nix/sandbox.nix` 開給沙盒的就是這個）。每一輪有自己的位址 `/mcp/<key>` 和 token，用 `--mcp-config` 交給 `claude -p`；這一輪結束，token 就失效。
- **一輪能用的工具**：不超過發出 `RunAgent` 的 plugin 自己的宣告。核心的工具是 `uses.tools` 裡現在能跑的；有 `uses.all_plugin_tools` 時再加上所有 plugin 提供的工具。名字裡的 `.` 換成 `__`（`homework.add` → `homework__add`），因為 MCP 的工具名字不能有 `.`。
- **Plugin 的工具**：呼叫變成給那個 plugin 的 `ToolCalled` 事件，它用 `Reply` 回答，結果回給模型。參數先照宣告檢查。Plugin 的 `update` 失敗或沒有 `Reply`，呼叫馬上失敗，不用等逾時。
- **核心的工具**：每次呼叫是一個 `UseTool`，id 是 `<一輪>/tool/<n>`，過閘門。放行的直接執行；要問的開一張卡片，工具馬上回傳「還沒做，等使用者批准」，這一輪就結束。使用者回答後，結果用 `CommandDone` 交給發出那一輪的 plugin；對話 plugin 收到後接續同一個 session 開新的一輪。
- **一輪的標記會在中途打開**：讀到會打開標記的工具結果、或呼叫了帶標記的 plugin，就打開，記成 `labels` 的 `AgentStep`，session 也記住。
- **卡片**：三種。`ask`（`AskUser`，回答變成 `UserAction`）、`approve`（閘門問）、`unsure`（重啟時 `External` 的工具做到一半）。卡片存下當時顯示的內容和它的 hash，回答要帶著那個 hash；內容不一樣就拒絕。`approve` 卡片列出每個關鍵參數的來源（「你打的」或「來源不明」），這一輪讀過不可信的內容時也寫明。批准或拒絕記成第二筆 `GateDecided`，`answer` 欄寫著選了什麼和卡片的 hash。
- **卡片的網頁**：`GET /` 列出在等的卡片和先留著的訊息，按鈕回答。用 token 登入，cookie 是 HttpOnly、SameSite=Strict，存的是 token 的 hash。頁面沒有 script，所有文字都跳脫，CSP 什麼都不載入；別的網站送來的 POST 會被拒絕。
- **推播**：核心用 ntfy 推一行字。`AskUser` 和批准的卡片推「哪個 plugin、要做什麼」；`FromSystem` 的 `Tell` 推第一行。Plugin 和助理不能自己推。
- **主動訊息的每日上限**（`[gate] proactive_per_day`，預設 10）：超過的 `FromSystem` 的 `Tell` 不顯示也不推，先留著；使用者下次在那段對話打字時一起顯示；卡片的網頁也列出來。
- **`Tell` 和 `Query` 的結果帶著 plugin 的標記**：plugin 用了會打開標記的工具、或收 feed，它的通知和查詢結果就帶那個標記。
- **測試用的核心工具**：`test.read`（ReadOnly，打開「私人」和「不可信」）、`test.write`（Reversible）、`test.send`（External）。標記和效果寫在核心裡；只有設定 `[dev] test_tools = true` 時能用，其他時候閘門第 1 條就拒絕。

用真的 `claude` 跑過（2026-12-18，Claude Code 2.1.341）：模型呼叫 `homework__add` 記下作業；呼叫 `test__send` 時開了卡片（收件人標成「你打的」）、這一輪結束；在 shell 和卡片的網頁批准後，同一個 session 開了新的一輪，回報寄出了。推播：核心的 `push.send` 經由 HTTPS 送一則到 ntfy.sh 的一個隨機 topic，手機的 ntfy app 收到了（晚了一陣子才出現）。ntfy.sh 的 topic 是公開的，正式用請在 `[push]` 填自己架的 ntfy 和 token。

## 我自己決定、規格沒寫清楚的地方

請看過，不對就改。

1. **宣告多了幾個欄位**：`uses.ask`、`uses.infer`、`uses.emits`、`subscribes.topics`、`subscribes.feeds`。`uses.all_plugin_tools` 是對話 plugin 的特別權限。
2. **指定給某個 plugin 的事件一定送到**：`CommandDone`、`TimerFired`、`ToolCalled`、`UserAction` 不看 `subscribes.events`。`subscribes.events` 只管廣播的 `UserMessage`。
3. **`Command` 的 id 是 `<事件>/<plugin>/<順序>`**：規格只寫事件和順序，但同一個事件會給好幾個 plugin，所以加上 plugin。
4. **`query` 沒有時鐘**：它只拿到狀態。要「七天內到期」，時間由呼叫的一方放在參數裡（`homework.due_soon` 收 `before`）。
5. **計時器的事件 `origin` 是 `FromSystem`**，`cause` 指向設它的那個事件。所以到期提醒算主動訊息。
6. **`AskUser` 的卡片格式是 `{title, body, choices}`**。沒有 choices 時，核心給一個「好」。
7. **plugin 現在由使用者直接載入**（`dev` 後面的資料夾）。第 4 步換成 propose、編譯、檢查、shadow、批准。
8. `log` 以外另有三張索引表：`event_targets`、`commands`、`timers`。它們都能從 `log` 重建，只是讓重啟和計時器簡單。

第 2 步：

9. **不用 `--bare`**：它完全不讀 OAuth 登入，就不能走訂閱額度。`Infer` 用 `--safe-mode`（不載入 CLAUDE.md、skills、plugins、hooks、MCP，登入照常）加上 `--setting-sources ""`、`--strict-mcp-config`、`--disallowedTools mcp__*`。`RunAgent` 從第 3 步起改了，見第 26 條。用一次真的執行確認過：模型收不到 CLAUDE.md、記憶和 hooks 的內容。**唯一漏進去的是帳號附帶的一段說明，帶著使用者的 email**；這是 Claude Code 自己加的，flag 關不掉。
10. **這台 macOS 上沒有真的沙盒**：後端和使用者用同一個 OS 使用者和 `~/.claude`（使用者選的），網路沒擋，環境變數也照傳。所以預設 `allow_shell = false`：後端只有 Read、Write、Edit、Glob、Grep，`--permission-mode acceptEdits`，Bash 會被拒絕。**但 `acceptEdits` 只限制寫入；Read、Glob、Grep 應該還能讀工作區外面的檔案**（例如家目錄裡的設定、`golem.db`），讀到的內容會留在 `AgentStep` 裡。要真的擋，要用 `nix/sandbox.nix` 的專用使用者當 `runner`。`nix/sandbox.nix` 開頭列了它還沒處理的地方：**名稱查詢經由 nscd 或 systemd-resolved 的 Unix socket 仍然能把資料帶出去**（要另外的 network namespace 才擋得住），所有 session 共用一個 OS 使用者。
11. **History 的 budget 單位是字元**，超過時丟掉最舊的。規格說超過的部分用 Infer 做摘要，**還沒做**，丟掉幾段記在 `AgentStep` 的 `dropped_history`。
12. **標記怎麼算**：每一段自己帶標記。主對話的訊息、`Memory`（第 5 步之前解析成空的，但仍然算）是「私人」；分享進來的內容、FeedItem 是「不可信」；工具的結果照核心的工具定義；**之前一輪的回覆和結果帶著那一輪的標記**。`Tell` 在歷史裡的 role 是 `notice`，不是 `assistant`；第 3 步起它帶著發出它的 plugin 的標記（第 30 條）。
13. **`RunAgent` 的 `tools`**：空的表示「宣告允許的全部」；有寫就只給寫的那些，但不會超過宣告。後端自己的工具只有檔案工具（和設定允許時的 shell）。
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

第 3 步：

26. **`RunAgent` 不用 `--safe-mode`**：它連 `--mcp-config` 給的 MCP server 也關掉，一輪就連不到 Golem 的工具伺服器（實際試過）。改用 `--setting-sources ""`、`--disable-slash-commands`、`--strict-mcp-config` 加上只有 Golem 的那一個 server、`--allowedTools mcp__golem`，和環境變數 `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`。用真的執行確認過：連得到工具伺服器；模型看不到使用者的 CLAUDE.md、工作區上層資料夾的 CLAUDE.md、記憶和 hooks；看得到的仍然只有帳號那段說明。Claude Code 內建的 plugin 仍會載入（`--safe-mode` 也一樣）。`nix/sandbox.nix` 的 wrapper 也設了這個環境變數，因為 sudo 會清掉環境。
27. **Token 在命令列上**：MCP 的設定（含這一輪的 token）是 `claude` 的參數，同一台機器上的其他使用者用 `ps` 看得到。它只在這一輪有效，也只能用這一輪的工具。**還沒擋的**：所有 session 共用一個沙盒使用者，所以一輪（有 shell 或能讀 `/proc` 時）看得到同時在跑的另一輪的 token，用那一輪的權限和標記呼叫工具。放進檔案或環境變數也一樣，同一個使用者都讀得到；要每個 session 一個 OS 使用者才擋得住（見第 10 條）。
28. **Plugin 提供的工具沒有 Effect**：效果只由核心定義（規格），而 plugin 的工具只在系統內跑它的 `update`。它真的要做對外的事，要回傳 `UseTool`，那時才過閘門。所以閘門只判斷核心工具的呼叫；plugin 工具的呼叫記成 `AgentStep` 和 `ToolCalled` 事件。Plugin 因為一輪的工具呼叫而回傳的 `Command`，用那一輪的標記過閘門，卡片上也標「不可信」。**還沒做到的**：那一輪的內容進了 plugin 的狀態之後，plugin 之後的 `Tell` 和 `Query` 只帶它宣告算出來的標記。`Reply` 只能由收到那個呼叫的 plugin 回答。
29. **測試用的核心工具放在核心的工具定義裡**（`step = 0`），不是由測試 plugin 宣告，因為 plugin 不能宣告效果。
30. **Plugin 的標記**：它 `uses.tools` 裡有會打開「私人」或「不可信」的工具，或有 `subscribes.feeds`，它的 `Tell`、`Query` 結果和提供給助理的工具結果就帶著那些標記。
31. **核心工具的結果進 context 時寫明是哪個工具**：「The tool test.send with {…} returned: …」。批准後接續的那一輪才知道結果是什麼的結果。
32. **「你打的」只比對這段對話裡使用者打的字**，分享進來的不算；值要是其中完整的一個詞（以空白和中英文標點分開），或整則訊息，才算。卡片上的值用 JSON 引號顯示，換行做不出假的一行。「記憶裡確認過的」要等第 5 步的記憶。不是 `RunAgent` 發出的 `UseTool`（plugin 自己的），用主對話比對。
33. **每日上限的「一天」用核心那台機器的本地時間**。
34. **重啟時**：一輪自己的工具呼叫、沒開卡片的，不重做（那一輪已經不在了），記成 interrupted；開了卡片、還沒回答的，卡片留著，之後照常回答；已批准、做到一半的 `External`，開一張 `unsure` 卡片問要不要重做。
35. **推播失敗不重送**：shell 會印出來，卡片和訊息仍在 Golem 裡。`push.url` 可以是 `http://`，但那樣 token 是明文。
36. **`unsure` 卡片的 id 是 `<command>#unsure-<n>`**：`External` 的工具一定先有一張回答過的 `approve` 卡片，用同一個 id 會開不出來。回答過的 `unsure` 卡片不再用：選了「重做」、重做時又被重啟打斷，就開下一張再問。
37. **重啟時補做等使用者的部分**：在等的（Asked）command 沒有卡片就補開；卡片回答了、但結果還沒開始做，就照那個回答再做一次。**還沒做到的**：`AskUser` 的回答，在標成完成和送出 `UserAction` 之間被重啟打斷，`UserAction` 會遺失。一輪逾時時，它正在跑的、已放行的工具結果只記在紀錄裡，不送給 plugin（送了會開新的一輪，可能一直重複）。批准時再檢查一次宣告；參數在開卡片前就照工具的定義檢查。
38. **卡片的網頁只看不清**：重新整理不會把先留著的訊息弄丟；按「已讀」（`POST /seen`）才清掉，而且只清掉頁面上顯示過的那幾則。
39. **工具伺服器只接受 Host 是 `127.0.0.1` 或 `localhost` 的請求**，擋 DNS rebinding。
40. **一輪在自己工作區放的檔案不會被載入**：用真的執行試過，在工作區放 `CLAUDE.md`、`.claude/settings.json`、`.claude/settings.local.json`（含 hooks 和 `permissions.allow: ["Bash"]`）和 `.mcp.json`，下一次執行都沒有載入，hook 沒有跑，也沒有 shell。

## 下一步

第 4 步：修改流程。Plugin repo、編譯、檢查、shadow、批准、載入、試用、退回。
