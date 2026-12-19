# Golem

個人助理。核心用 Gleam 寫，功能是跑在 WASM 裡的 plugin。規格見「Golem 規格 v2：核心、primitive 與 plugin」。

目前完成第一版實作順序的**第 1 步：事件紀錄、核心迴圈和 WASM 的執行**、**第 2 步：RunAgent、Infer 和對話 plugin**、**第 3 步：工具伺服器和閘門**、**第 4 步：修改流程**、**第 5 步：記憶和第一個 connector（Gmail，唯讀）**，**第 6 步：節點和工作階段**，**第 7 步：畫面（view 和沙盒的 iframe）**，和**第 8 步：OpenAI 後端（Sign in with ChatGPT）**。規格的第 8 步原本是 Codex 後端，改成用 Sign in with ChatGPT 直接呼叫 OpenAI 的 API，用的是使用者自己 ChatGPT 方案的額度（見第 81 條）。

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
| `node/` | 節點的程式（`golem-node`，Rust，自己一個 Cargo workspace） |
| `nix/node.nix`、`nix/node-darwin.nix` | 節點的 NixOS 和 nix-darwin module |

## 開始

```sh
nix develop            # 或 direnv allow
mix local.hex --force  # 只要做一次：Gleam 用 mix 編 Wasmex
cargo build --release --target wasm32-unknown-unknown
cargo test
cargo build --manifest-path node/Cargo.toml   # 節點；core 的測試會用到
cargo test --manifest-path node/Cargo.toml
cd core
gleam run -- vendor    # 只要做一次，要網路：放好 plugin 能用的 crate
gleam test
```

試用：

```sh
cd core
gleam run -- dev --db golem.db ../plugins/echo ../plugins/homework
```

打的每一行都是主對話裡的一則 `UserMessage`。沒有裝對話 plugin 時，`dev` 會從 `../plugins/conversation` 裝上當底的那一份，所以每一行都會開一輪 `claude -p`，回覆即時印出來。核心的設定用 `--config golem.toml`，格式寫在 `core/src/golem/config.gleam` 的開頭；設了 `[http]` 就會開 `POST /share` 和卡片的網頁（`GET /`）；設了 `[push]` 就會推播到 ntfy；設了 `[gmail]` 並跑過一次 `gleam run -- gmail-login` 就能用 `gmail.read`；設了 `[openai]` 並跑過一次 `gleam run -- openai-login` 就能用 ChatGPT 的方案（見第 8 步）；設了 `[nodes.<名字>]`（要有 `[http]`）節點就能連 `GET /node`；`[dev] test_tools = true` 打開測試用的核心工具。`echo` 的特殊指令：

| 打的字 | echo 做什麼 |
|---|---|
| 任何字 | `Tell` 回來，再 `Emit` `echo.heard` |
| `/timer 2026-12-18T09:00:00Z` | `SetTimer` |
| `/query 2027-01-01T00:00:00Z` | `Query` `homework.due_soon` |
| `/forbidden` | `UseTool gmail.send`，宣告沒寫，整批被拒 |
| `/panic`、`/loop`、`/many` | trap、fuel 用完、超過 32 個 `Command` |
| `/infer <問題>` | `Infer`，要求回覆符合 `{"answer": string}` |
| `/infer-api <模型> <問題>` | 同上，但走 OpenAI 後端（`Api`）；要先設 `[openai]` 並登入 |
| `/peek <事件>` | `Infer` 讀那個事件；不是送給 echo 的會被拒絕 |
| `/ask <問題>` | `AskUser`，選項是「好」和「不要」；回答會 `Tell` 回來 |
| `/send <收件人> <內容>` | `UseTool test.send`（`External`），閘門開卡片問你；要先打開 `test_tools` |

Shell 裡還有 `:cards`（在等你的卡片）、`:answer <卡片> <選項>`、`:held`（超過每日上限先留著的訊息）、`:log`、`:trace <command id>`、`:replay <plugin>`、`:plugins`、`:rollback <plugin>`、`:memory [主題]`（不給主題是索引）、`:sessions`（節點、主題和工作階段）、`:session 機器 資料夾 要做的事`、`:in 主題 要做的事`、`:next 工作階段 要做的事`、`:topic 名字 機器 資料夾`、`:stop 工作`。網頁上是 `GET /sessions`。`dev` 後面的資料夾只裝還沒裝的 plugin；已經裝的要改，走 `plugin.propose`，或加 `--reinstall` 直接換（不經檢查和批准，開發用）。不開 shell 時也能用：`gleam run -- log`、`trace`、`replay`、`plugins`。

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

## 第 4 步做了什麼

- **Plugin repo**：核心管的一個 bare git repo（`[plugins] repo`，預設 `golem-plugins.git`）。`dev` 第一次啟動時從 `../plugins` 放進 `conversation`、`echo`、`homework`。`main` 是已批准的版本；每個提案是 `refs/proposals/<id>` 的一個 commit。核心的 git 指令不讀使用者的 git 設定（簽章、hooks）。
- **助理在哪裡寫**：一輪能用 `plugin.propose` 時，它的工作區有 `plugins/`（已批准的 plugin 的檔案，沒有 git）、`PLUGINS.md`（怎麼寫 plugin、宣告和測試）和 `golem-sdk/`（SDK 的原始碼）。每一輪開始時，`main` 上變過的 plugin 資料夾換成現在的版本。對話 plugin 的宣告現在有 `uses.tools = ["plugin.propose"]`。
- **`plugin.propose`**（`plugin`、`message`）：核心從工作區複製那個資料夾，只收 `golem.toml`、`Cargo.toml`、`README.md`、`src/**/*.rs`、`tests/*.json`；有連結、別的檔案、不是一般檔案（例如 FIFO）或超過 1 MiB 就拒絕。助理的複本比 `main` 舊（中間批准或退回過別的版本）也拒絕。在自己的 clone 裡 commit，然後編譯、檢查。呼叫馬上回傳「檢查中」，這一輪結束；結果用 `CommandDone` 回到對話，開新的一輪。一次只檢查一個提案（任何 plugin）；同一則訊息失敗 3 次後，助理要停下來告訴使用者。
- **編譯**（`build.gleam`）：`Cargo.toml`、workspace、cargo 的設定都由核心寫，只用允許的 crate（SDK、`serde`、`serde_json`），沒有 `build.rs`；plugin 的檔案只拿 `src/**/*.rs`。cargo 用空的環境、自己的 home 和暫存資料夾、`--offline` 和事先放好的 crate（`gleam run -- vendor`）。在 macOS 上跑在 `sandbox-exec` 裡：沒有網路（含 loopback、DNS、Unix socket）、只能寫編譯的資料夾、讀不到 `/Users`、`/private/tmp`、`/private/var/folders`（工具鏈、SDK 的複本和 crate 除外）、不能送信號給外面的程式。這些都實際試過：編譯時跑的程式連不到工具伺服器和網頁的 port、連不到外網、查不到 DNS、讀不到家目錄、看不到別的程式。
- **檢查**（`checks.gleam`）：模組載得進來、匯出 `golem_init`、`golem_update`、`golem_reads`；`golem.toml` 的名字和資料夾一樣；測試全部通過；讀得懂現在的狀態，不然用 `migrate` 轉；最近 50 個事件的重播，和現在的版本回傳的 `Command` 比；宣告用白話列出能做的事，新的標「（新增）」，拿掉的另外列。
- **測試的格式**：`tests/<名字>.json`，一串事件，每個事件後應該回傳的 `Command`。核心在編好的 WASM 上跑，所以不跑 plugin 的原生程式碼。這也正是獨立驗證要看的「哪些事件進去，哪些 Command 出來」。
- **獨立驗證**：一次 `claude -p`（`Infer`，沒有工具），只看這段對話裡使用者打的字（最近 10 則）、核心讀出來的「它能做的事」（改現有的 plugin 時分成原本就有的和新增的）、測試的步驟和重播的數字，看不到原始碼、宣告的原文、測試的名字和助理的說明。有疑慮時，第一次退回給助理；同一個對話、同一個 plugin 再提出還有疑慮，就送到卡片上，列出疑慮。
- **卡片**：新的種類 `change`。寫這個 plugin 能做什麼、新增的權限、測試、狀態、重播、驗證的結果和 commit；提出它的那一輪讀過不可信的內容時，另外註明。宣告裡的名字和說明每項只佔一行、有長度上限。hash 只蓋住這些；shadow 的即時數字另外顯示，不算在 hash 裡。
- **Shadow**：改現有的 plugin 時，新版從現在狀態的一份複本開始，每個事件在舊版處理完之後也給它算，`Command` 不過閘門、不執行，只比對。記成 `shadow: true` 的 `UpdateRan`。卡片的網頁和 `:cards` 即時列出幾個一樣、幾個不一樣，和前 5 個不一樣的。重啟後從當時的狀態重新開始。
- **批准和載入**：先確認 plugin 還是提案時的那一版（比的是整個版本：模組、宣告和來源）；舊版的狀態讀得懂就直接用，不然 `migrate`。存下舊版的快照，換上新版，記 `PluginChanged`（`by: assistant`、`approved_by: user`、依據的訊息、提案、commit、卡片的 hash），repo 的 `main` 合進那個 commit（在核心的迴圈外做）。同一個 plugin 其他在等的提案變成過時。換版本時先開好新的 worker 才寫資料庫，從存下的位置把還沒處理的事件重送；每個 worker 有自己的編號，舊 worker 算到一半的結果一律丟掉，即使之後退回到同一個模組。
- **試用**：新版處理的前 5 個事件裡有 2 個失敗，自動退回。新的 plugin 沒有上一版，試用失敗就移除。
- **退回**：換回上一版的 `.wasm`、宣告和那時的狀態，記 `PluginChanged`（`rollback: true`）。每次退回用掉一個版本，所以再退一次是再往前一版，不會往回跳。新版期間處理過的事件開一張 `resend` 卡片，問要不要再送給它（送的是複本，`cause` 指向原本的事件）。手動退回：`:rollback <plugin>`，或卡片網頁上 plugin 旁的「退回」（帶著頁面看到的版本，按兩次不會退兩次）。對話 plugin 最多退回到當底的那一份。
- **SDK**：`plugin!` 多匯出 `golem_reads`，核心用它問新版讀不讀得懂一個狀態。

## 第 5 步做了什麼

- **記憶**（`memory.gleam`）：核心的一部分。每條是一句話（200 字以內），掛在一個主題下：使用者自己（`owner`）、人（`people/N`）或專案（`projects/N`）。種類是事實（fact）、偏好（preference）或位置（pointer，`to` 寫東西在哪）；來源是 `said`（使用者說的）或 `extracted`（從讀到的內容抽出來的），帶著依據的事件或來源。人的地址是主題的欄位，只有使用者在記憶頁設。每個主題有字數上限（使用者 1,500、其他 2,000），超過 80% 記憶頁會說快滿了，滿了就不收。每次變動記成 `MemoryChanged`。
- **寫入的四條規則，由程式檢查**：從讀到的內容抽出來的不能是偏好；內容不能有 email 和網址；低信任不能取代高信任（`extracted` 要取代 `said` 時放在旁邊，標「和現有的條目矛盾」）；閘門不讀記憶。
- **`memory.propose`**：使用者的訊息直接開了這一輪、裡面說了「記住」（或「記下」「remember this」等），而且這一輪沒讀過不可信的內容、條目不取代別的條目時，由一次 `Infer` 當 reviewer 檢查，它只看那則訊息和那個條目；通過就生效，不通過就開卡片問使用者。其他情況一律開卡片（種類 `memory`，選項「記下」「不要」）。讀過不可信內容的一輪提出的條目算 `extracted`，卡片上會警告。草稿 14 天沒確認就過期，不會自動生效；卡片晚於期限才回答也不會生效。提出時要建的新主題先是「待定」的：不進索引、不載入，條目記下了才建立；待定的主題最多 20 個；草稿都被拒絕或過期的待定主題會被清掉，使用者在記憶頁新增同名的主題時，待定的那個直接變成正式的。核心在檢查途中停掉，重開時那個草稿會開卡片；卡片已經回答但還沒套用的，重開時套用。
- **`memory.read`**：不給主題是索引，給主題（id、名字或別名）是那個主題生效的條目；還在等確認的草稿不給，因為它的內容可能來自不可信的內容。會打開「私人」。
- **載入**：`Memory(Auto)` 的一輪，一定載入主題索引和使用者自己的條目；其他主題的名字或別名出現在這一輪的輸入裡，就載入那個主題。主題超過 20 個時，另外用一次 `Infer`（只看輸入和索引）挑主題，挑到的放在 prompt 前面。到期（`until` 過了）的條目不載入。載入的主題記在 `AgentStep` 的 `context` 和 `memory` 兩步裡，連同記憶的版本（最後一筆 `MemoryChanged` 的 seq）。
- **Session 只送差額**：接續的一輪只送這個 session 還沒收過的條目。收過的條目被取代、刪掉或到期，或收過的地址被改掉，這一輪就開新的 session、從紀錄重建，模型才不會留著舊的那條。
- **封存**：90 天沒有被任何一輪載入的主題封存：不進索引、不載入，條目都留著；名字再出現在輸入裡就拿回來。記憶頁也能手動拿回來。
- **記憶頁**（`GET /memory`）：列出每個主題的條目和字數；可以新增主題和條目、刪掉條目、合併同一個主題、同一種、同一個來源的條目（新的一條帶著原本所有的依據）、設別名和地址。這裡改的立刻生效。
- **卡片上的「記憶裡確認過的」**：對外工具的卡片上，參數的值是記憶裡某個人的地址時這樣標。只是標示，閘門照樣問。
- **Gmail**（`gmail.gleam`）：`gmail.read` 用 `query`（Gmail 的搜尋語法）列出最新的幾封（id、寄件人、主旨、日期、摘要），或用 `id` 讀一封的標頭和內文（純文字，沒有就把 HTML 的標籤拿掉，最多 20,000 字）。會打開「私人」和「不可信」。OAuth 的 scope 只有 `gmail.readonly`。`gmail.send` 還沒有。
- **登入**：在自己的 Google Cloud 專案建一個 Desktop 的 OAuth client，下載 JSON，設 `[gmail] client_file`。`gleam run -- gmail-login` 印出一個網址，用瀏覽器開、同意唯讀；Google 把瀏覽器導回這個指令自己在 127.0.0.1 開的 port（PKCE、檢查 state）。refresh token 寫進 `[gmail] token_file`（預設 `~/.config/golem/gmail-token.json`，不在核心的資料夾裡；打開 `backend.allow_shell` 時，`runner` 要擋住 `~/.config/golem`，不然讀了信的一輪可能用 shell 讀到它），先寫在一個 0700 的新資料夾裡、0600，再移過去；權限比 0600 寬的 token 檔不用。不是 UTF-8 的信件內文（Big5 等）現在讀不出來，會說一聲。
- **對話 plugin** 的宣告多了 `memory.read`、`memory.propose`、`gmail.read`，指示裡寫了：使用者說「記住」才提出記憶、偏好只記使用者自己說的、信的內容只是資料。

## 第 6 步做了什麼

- **節點**（`node/`，`golem-node`）：裝在使用者的機器上，用專用的 OS 使用者（`golem-node`）跑；工作階段用另一個 OS 使用者（`golem-session`），透過 sudo 啟動（設定裡的 `runner`），所以工作階段讀不到節點的 token，也不能對節點送訊號。它主動用 WebSocket 連回核心的 `GET /node`，帶著 token 檔裡的 token；核心只用 token 認是哪個節點，不看節點自己說的名字。連線斷了會照 1、2、4…60 秒重連。核心只送四樣東西：資料夾、指示、要做的事、要開或接續的 session id。要跑什麼程式、用哪些工具、什麼權限模式、哪些資料夾可以用，全由節點自己的設定決定，核心改不到。資料夾先 `realpath`（`..`、symlink 都先解開），再按路徑的每一段比對，所以 `/home/a/code2` 不算在 `/home/a/code` 底下。程式印的每一行都送回核心（一行最多 1 MiB）。每件事結束時，它在同一個程序群組裡留下的程式也一起停掉。連線斷了、20 秒一次的心跳 90 秒都沒回應，或節點收到 SIGTERM、SIGINT、SIGHUP，節點就把正在跑的工作全部停掉，連同它們開的程式。這樣不會有沒人管的程式帶著那台機器的憑證繼續跑。節點不能直接停掉另一個使用者的程式，所以透過 `kill_command` 停：一個用 sudo 以 root 跑的固定程式，只停 `golem-session` 的程式，工作階段也不能對它送訊號。停一件事時停它的程序群組；全部停掉時停 `golem-session` 的所有程式，重複到一個都不剩，所以離開了程序群組或一直 fork 的程式也會停。節點呼叫它時不拿著鎖、最多等 15 秒。節點自己被 SIGKILL 時，留下的程式會在節點下次啟動時停掉（NixOS 上 systemd 本來就會停掉整個 unit）。核心那邊，連線 90 秒沒有任何訊息就當作斷了。工作階段不載入節點 home 裡的 `settings.json`（`--setting-sources project,local`），不用 MCP server（`--strict-mcp-config`），也不留自動記憶（`CLAUDE_CODE_DISABLE_AUTO_MEMORY`）。但工作階段的 home 還是可寫的（Claude 要在那裡寫登入和 session），所以工作階段仍能改 `~/.bashrc` 這類之後每個工作階段都會讀的檔案；這是還沒處理的缺口。節點的 home 不能在 `folders` 裡面。
- **工作階段**（`work.gleam`、`core.gleam`）：每個工作階段屬於一個主題，有一台機器、一個資料夾和一個後端的 session；交代下一件事時接續同一個 session。同一個工作階段一次只跑一件事。開工作階段有兩條路，照規格：
  - 使用者自己開：shell 或 `/sessions` 頁面，不過閘門。
  - 助理用 `session.start`（External）：每次都開卡片問使用者，卡片上有機器、資料夾和要做的事；接續一個工作階段時也要寫明它的機器和資料夾，對不上就拒絕。節點沒連上、沒有這台機器、或資料夾不在節點的清單裡，在開卡片之前就拒絕。卡片和 shell 上，機器寫回來的文字會去掉控制字元和方向字元。
- **紀錄**：程式印的每一行都記成 `WorkStep`（一件事最多 5000 行，之後的不記，但結果照樣算），開始和結束記成 `WorkStarted` 和 `WorkEnded`。工作裡面的指令不過閘門，但全部留紀錄。
- **結束**：每件事做完、失敗、被停掉或被打斷，都會產生一個 `FeedItem` 事件（feed 是 `sessions`，訂閱了的 plugin 才收到，標成「私人」和「不可信」），並在主對話開一張卡片（種類 `work`，選項「知道了」），上面有機器、資料夾、交代的事和結果。助理用 `session.read` 讀結果：這個工具會打開「私人」和「不可信」，因為結果是那台機器上的工作階段自己寫的。
- **停止**：一件事的時間上限是 `[nodes] run_timeout_s`，預設兩小時，到了就停。使用者可以 `:stop`。節點斷線時，它正在跑的事標成「被打斷」。核心重開時，還在跑的事也標成「被打斷」並開卡片。
- **主題**：主題記著常用的機器和資料夾；使用者用 `:topic` 或頁面設定，用 `:in 主題 …` 開工作階段時拿來用。助理的 `session.start` 一定要寫明機器和資料夾，不會用主題的預設值，所以卡片上看到的就是實際要用的。沒給主題時，主題用資料夾的名字。
- **部署**：`nix/node.nix`（NixOS）和 `nix/node-darwin.nix`（nix-darwin）有一樣的選項：`name`、`core`、`tokenFile`、`folders`、`user`、`sessionUser`、`sessionHome`、`claude.*`（macOS 另外要 `uid`、`sessionUid`）。兩個 module 都加 sudo 規則（見 `nix/node-session.nix`），不用 pty：`golem-node` 只能以 `golem-session` 的身分跑啟動 claude 的程式，以 root 跑停程式的程式。啟動 claude 的程式由節點決定參數，所以節點實際上能以 `golem-session` 跑任何東西；節點是兩者中比較可信的那個。NixOS 上工作階段用 `setpriv --no-new-privs` 啟動，所以 setuid 程式（su、crontab、sudo）對它沒用；macOS 沒有這個。
  - NixOS：systemd 把整個檔案系統對它（和它啟動的工作階段）設成唯讀，只有兩個 home 和那些資料夾可以寫。`/home`、`/root` 換成空的資料夾，只把那些資料夾掛回去，所以讀不到其他人 home 裡的檔案。資料夾設 ACL（`golem-session` 讀寫，`golem-node` 只能通過）；token 用 systemd credential 傳，只有 `golem-node` 讀得到。sudo 需要 unit 沒有 `NoNewPrivileges`，所以會打開它的那些設定（`ProtectKernelTunables` 等）都沒用；工作階段自己由 `setpriv` 補上。工作階段和節點共用 unit 的 `TasksMax`，用光時節點暫時無法啟動停程式的程式（寫在 module 開頭）。
  - macOS：沒有 systemd 的沙盒，限制只靠專用的 OS 使用者和 ACL。上層的資料夾要給 `search`，所以上層資料夾裡「其他人可讀」的檔案，知道名字就讀得到。token 檔要只讓 `golem-node` 讀得到（sops-nix：owner 設成它，mode 0400）。
  - 還沒處理的缺口（寫在 module 開頭）：工作階段可以改它自己 home 裡的 shell 設定（`~/.bashrc`），之後每個資料夾的工作階段都會跑到；也可以改同一個資料夾裡下一個工作階段會跑的東西（`.claude/settings.json`、`.git/hooks`），在那個資料夾工作的人也會跑到。
  - flake 有 `packages.<system>.golem-node`、`nixosModules.node`、`darwinModules.node`。
  - 工作階段的使用者要自己登入一次 `claude`：`sudo -u golem-session -H claude login`。
  - token 還是可能被偷（例如從部署的機器上）。拿到 token 的人可以冒充這台機器連上來，這時核心會說「從新的連線連上，舊的連線關掉了」並留紀錄；真的節點不在線時，冒充的連線不會有通知。

## 第 7 步做了什麼

- **頁面**（`view_page.gleam`、`http.gleam`）：`/views` 列出有畫面的 plugin，`/view/<plugin>` 把它的畫面放在 iframe 裡。plugin 的 `view` 在 HTTP 的 process 裡跑，不佔核心的迴圈；用的是它已經存下的狀態。`view` 出錯時，iframe 裡顯示原因。
- **沙盒**：iframe 是 `sandbox="allow-same-origin allow-forms"`，畫面裡的 script（包括 `onclick` 這類屬性）都不會跑。畫面自己的回應另外帶 CSP：只載入 `data:` 的圖片和它自己的 inline CSS，不能連網路，遠端圖片和 CSS 的 `url()` 都不載入，表單送不出去（`form-action 'none'`），而且再 sandbox 一次。外層頁面的 `frame-src 'self'` 讓 iframe 不能跳到別的網站。`<a>`、`<area>`、`<meta>`、`<link>`、`<base>`、`<template>`、`<math>` 和嵌入別的文件的標籤（`<iframe>`、`<object>` 等）會被改成文字，所以畫面裡沒有連結、不能用 refresh 跳走、不能叫瀏覽器查網域名稱，也沒有 shadow root 或內層的 frame。畫面只在 iframe 裡給（看瀏覽器送的 `Sec-Fetch-Dest`），不能單獨打開；瀏覽器只對 HTTPS 和 localhost 送這個 header，用一般的 HTTP 從別的名字連時這個檢查沒有作用。
- **按鈕和表單**：外層頁面有一段核心自己的 script，用每次不同的 nonce 放行，只有它能跑。它在 iframe 裡接收：
  - 按下帶 `data-action` 的元素：送出那個 action，值是 `data-value`（是 JSON 就當 JSON，不是就當文字，沒有就是 `null`）；
  - 送出表單：action 取送出的按鈕或表單上的 `data-action`，值是表單欄位組成的物件（同一個名字出現多次就是 list）。密碼欄位一律不送，因為瀏覽器可能幫它填上 Golem 的登入 token。
  核心把它變成那個 plugin 的 `UserAction`（來源 `View`，`FromUser`），等 plugin 跑完（最多 5 秒）再重新載入畫面；載入完之前再按不會送出。script 只透過外層頁面自己的 prototype 碰畫面裡的東西，所以畫面用同名的元素蓋掉 `addEventListener` 這類屬性也沒用（DOM clobbering）；iframe 顯示的不是這個 plugin 的畫面時，它會換回來，不會接收那一頁的點擊。
- **例子**：`homework` 的畫面每一項有「做完了」的按鈕（`done`，值 `{"index": n, "title": …}`；那個位置的標題對不上就不動，所以舊的畫面不會刪錯項目），下面有新增作業的表單（`add`，標題最多 200 字）。有期限的作業在到期前按了「做完了」，到期時就不再提醒；之後新增同名、有期限的作業照樣會提醒。
- **順便修的 bug**：頁面原本送 `Referrer-Policy: no-referrer`，瀏覽器因此在表單送出時帶 `Origin: null`，被同站檢查擋下，在 Chromium 上連登入都不行。改成 `same-origin`。

## 第 8 步做了什麼

- **登入**（`openai_auth.gleam`）：`gleam run -- openai-login` 在 `127.0.0.1:1455/auth/callback`（`[openai] redirect_port`）等 OpenAI 回來，印出 auth.openai.com 的網址，你在瀏覽器登入 ChatGPT、允許 Golem。OAuth 加 PKCE。第一次登入時 Golem 註冊成一個 app（`client_id=dynamic_agent_client`），OpenAI 在回來的網址上給它自己的 client id；之後的登入和每次換 token 都用這個 id，不會再註冊一次。`ext_agent_host_id` 每個安裝做一次，之後一直用同一個。Golem 跑在沒有瀏覽器的機器上時，先 `ssh -L 1455:127.0.0.1:1455 那台機器` 再登入。只有 Plus 和 Pro 的帳號能用。
- **Token**：存在 `[openai] token_file`（預設 `~/.config/golem/openai-token.json`，0600），有 client id、host id、access token、refresh token 和到期時間。access token 一小時；剩不到兩分鐘時先換新。refresh token 每次換新都會換成新的一個，舊的就不能再用，所以換新時拿一個鎖，兩輪不會同時換。OpenAI 說 refresh token 不能用了（`invalid_grant`、`refresh_token_reused` 這幾個錯誤碼，例如過了 30 天沒用），就清掉 token、留著 client id 和 host id，錯誤訊息請你重新登入；別的錯誤不清。清之前先確認檔案裡還是同一個 refresh token，所以核心在跑的時候重新登入，不會被它清掉。Token 不進事件紀錄、記憶或 prompt。
- **主對話**：設了 `[openai] main = true` 而且登入過，對話 plugin 的每一輪改用 OpenAI；沒登入時照舊用 Claude Code。對話 plugin 不用改。迴圈在核心裡（`openai.gleam`），跑在那一輪自己的 process：送 request → 讀串流 → 模型要呼叫工具時，照它說的呼叫 → 把結果送回去 → 直到模型不再呼叫工具。工具呼叫走和 Claude Code 一樣的工具伺服器那條路（只是不經 HTTP），所以每次呼叫都是一個 command、過閘門、會打開標記、要批准的照樣開卡片並結束這一輪。回覆的文字照樣即時顯示在對話裡；每一步記成 `AgentStep`（`init`、`assistant`、`tool_result`）。一輪最多 40 次 request。
- **檔案工具**（`files.gleam`）：這個後端沒有自己的檔案工具，所以核心給三個：`file_list`、`file_read`（最多 256 KiB）、`file_write`（最多 1 MiB），只能碰這個 session 的工作區。這樣助理照樣能讀 `PLUGINS.md`、寫 plugin，再用 `plugin.propose` 提出；沒有 shell，編譯和測試照舊由核心在提出時做。名字只有一個 `_`，所以不會和工具伺服器上的工具（都是 `a__b`）撞名。
- **私人的工作區**：檔案工具在核心的 process 裡、用核心的使用者跑。所以 OpenAI 的輪不用一般的工作區（沙盒的使用者能寫，可能趁工具執行時把資料夾換成連結），而是用 `<workspaces>.openai/work/<plugin>/<session>`；`<workspaces>.openai/` 是 0700，只有核心的使用者能開（`nix/sandbox.nix` 會建好它；它的上一層不能讓沙盒的使用者寫）。另外還檢查：路徑一定是相對的、不能有 `..`、路徑上任何一段都不能是連結；有其他 hard link 的檔案不讀；寫入是寫一個新檔再換上去，不會經過連結寫到別處。
- **Session**：這個 API 不存東西（每次都 `store: false`、`stream: true`），所以 Golem 自己存：每個有名字的 session 一個 JSON 檔，放在 `<workspaces>.openai/sessions/`，裡面是送出和收到的 item。每一輪成功後寫一個新檔；核心存下新的 id 時刪掉舊檔，一輪失敗、session 不再接續、或換到 Claude Code 時也刪掉；session 的 id 以 `openai-` 開頭，所以在 Claude Code 和 OpenAI 之間切換時不會接錯 session，而是重新建一個。檔案超過 400 KB、或不見了，就當成 session 不見了，核心從事件紀錄重新組 context，和 Claude Code 弄丟 session 時一樣。
- **Infer**：plugin 的 `Infer` 指定 `Api(model)` 時走 OpenAI，用那個模型；沒設 `[openai]` 或沒登入時失敗並說明原因。核心自己的 `Infer`（「記住」的 reviewer、修改的獨立驗證、挑記憶主題）在設了 `[openai]` 而且登入過時也改用 OpenAI，用 `[openai] model`。`ClaudeCli` 照舊用 `claude -p`。有 `output` schema 時送 `text.format`（`json_schema`），核心照舊自己檢查回覆。
- **錯誤**：用量到上限（429，或串流裡的 `error` 事件）的訊息附上 https://chatgpt.com/settings/usage；帳號不能用、暫時不能用、登入不被接受，各有一句說明。串流沒有 `response.completed` 就結束，當成失敗。
- **停下**：核心停下時，串流中的 request 會取消；同一回合裡還沒做的工具呼叫不再做，時間用完也一樣。
- **Codex**：`RunAgent` 的 `Codex` 和 `Infer` 的 `CodexCli` 都會失敗，錯誤訊息指到 `[openai]`。schema 和 SDK 沒改。
- **測試**（`core/test/openai_test.gleam`）：用一個在 127.0.0.1 上的假 OpenAI（token 端點和 `/v1/responses` 的串流），不會呼叫真的 OpenAI。測了登入的網址和兩次登入、換 token（包括不清掉登入的錯誤）、十輪同時要 token 時只換一次、主對話的整個迴圈（工具過閘門、檔案工具、串流、接續 session、只留一個 session 檔）、session 不見時重建、沒登入時用 Claude Code、錯誤、`Infer`（包括核心自己帶 schema 的）和檔案工具擋路徑。
- **沒有驗證的**：我沒有 ChatGPT 帳號可以試，所以**沒有對真的 OpenAI 跑過**。登入流程、`text.format`、function tool 的格式、模型名稱都是照文件寫的，要你登入後試過才知道。

## 我自己決定、規格沒寫清楚的地方

請看過，不對就改。

1. **宣告多了幾個欄位**：`uses.ask`、`uses.infer`、`uses.emits`、`subscribes.topics`、`subscribes.feeds`。`uses.all_plugin_tools` 是對話 plugin 的特別權限。
2. **指定給某個 plugin 的事件一定送到**：`CommandDone`、`TimerFired`、`ToolCalled`、`UserAction` 不看 `subscribes.events`。`subscribes.events` 只管廣播的 `UserMessage`。
3. **`Command` 的 id 是 `<事件>/<plugin>/<順序>`**：規格只寫事件和順序，但同一個事件會給好幾個 plugin，所以加上 plugin。
4. **`query` 沒有時鐘**：它只拿到狀態。要「七天內到期」，時間由呼叫的一方放在參數裡（`homework.due_soon` 收 `before`）。
5. **計時器的事件 `origin` 是 `FromSystem`**，`cause` 指向設它的那個事件。所以到期提醒算主動訊息。
6. **`AskUser` 的卡片格式是 `{title, body, choices}`**。沒有 choices 時，核心給一個「好」。
7. **plugin 由使用者直接載入**（`dev` 後面的資料夾）：第 4 步起只裝還沒裝的；已經裝的要用 `--reinstall` 才換，而且不經檢查和批准，只給開發用。正式的路是 `plugin.propose`。
8. `log` 以外另有三張索引表：`event_targets`、`commands`、`timers`。它們都能從 `log` 重建，只是讓重啟和計時器簡單。

第 2 步：

9. **不用 `--bare`**：它完全不讀 OAuth 登入，就不能走訂閱額度。`Infer` 用 `--safe-mode`（不載入 CLAUDE.md、skills、plugins、hooks、MCP，登入照常）加上 `--setting-sources ""`、`--strict-mcp-config`、`--disallowedTools mcp__*`。`RunAgent` 從第 3 步起改了，見第 26 條。用一次真的執行確認過：模型收不到 CLAUDE.md、記憶和 hooks 的內容。**唯一漏進去的是帳號附帶的一段說明，帶著使用者的 email**；這是 Claude Code 自己加的，flag 關不掉。
10. **這台 macOS 上沒有真的沙盒**：後端和使用者用同一個 OS 使用者和 `~/.claude`（使用者選的），網路沒擋，環境變數也照傳。所以預設 `allow_shell = false`：後端只有 Read、Write、Edit、Glob、Grep，`--permission-mode acceptEdits`，Bash 會被拒絕。**但 `acceptEdits` 只限制寫入；Read、Glob、Grep 應該還能讀工作區外面的檔案**（例如家目錄裡的設定、`golem.db`），讀到的內容會留在 `AgentStep` 裡。要真的擋，要用 `nix/sandbox.nix` 的專用使用者當 `runner`。`nix/sandbox.nix` 開頭列了它還沒處理的地方：**名稱查詢經由 nscd 或 systemd-resolved 的 Unix socket 仍然能把資料帶出去**（要另外的 network namespace 才擋得住），所有 session 共用一個 OS 使用者。
11. **History 的 budget 單位是字元**，超過時丟掉最舊的。規格說超過的部分用 Infer 做摘要，**還沒做**，丟掉幾段記在 `AgentStep` 的 `dropped_history`。
12. **標記怎麼算**：每一段自己帶標記。主對話的訊息、`Memory`（第 5 步起載入記憶的條目）是「私人」；分享進來的內容、FeedItem 是「不可信」；工具的結果照核心的工具定義；**之前一輪的回覆和結果帶著那一輪的標記**。`Tell` 在歷史裡的 role 是 `notice`，不是 `assistant`；第 3 步起它帶著發出它的 plugin 的標記（第 30 條）。
13. **`RunAgent` 的 `tools`**：空的表示「宣告允許的全部」；有寫就只給寫的那些，但不會超過宣告。後端自己的工具只有檔案工具（和設定允許時的 shell）。
14. **`CommandDone` 的值**：`RunAgent` 和 `Infer` 都回傳 `{"text", "output", "session"}`。寫在 `schema/README.md`。
15. **對話的歷史是一張索引表 `conversation_items`**：使用者的訊息、串流到這個對話的回覆、`Tell`。內容留在 `log`，表裡只有位置。
16. **當底的對話 plugin**：就是 `plugins/conversation`。`dev` 在沒有對話 plugin 時裝上它。它是對話 plugin 的第一個快照，所以退回最遠退到它；它不會被移除。
17. **`/share` 只聽 127.0.0.1，要 token**：從手機用要另外放在 HTTPS 的 reverse proxy 後面。PWA 和 `share_target` 的 manifest 還沒做（使用者決定這一步只做端點），所以手機上還沒實際分享過。
18. **`Codex`、`OnNode`、`Api`**：回傳 `CommandDone` 錯誤，寫明第幾步才有。（`OnNode` 從第 6 步起改成說明要用 `session.start`，見決定 69。第 8 步起 `Api` 走 OpenAI 後端，`Codex` 和 `CodexCli` 的錯誤指到 `[openai]`，見決定 81 和 90。）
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
32. **「你打的」只比對這段對話裡使用者打的字**，分享進來的不算；值要是其中完整的一個詞（以空白和中英文標點分開），或整則訊息，才算。卡片上的值用 JSON 引號顯示，換行做不出假的一行。「記憶裡確認過的」從第 5 步起有：值是記憶裡某個人的地址（第 5 步的卡片）。不是 `RunAgent` 發出的 `UseTool`（plugin 自己的），用主對話比對。
33. **每日上限的「一天」用核心那台機器的本地時間**。
34. **重啟時**：一輪自己的工具呼叫、沒開卡片的，不重做（那一輪已經不在了），記成 interrupted；開了卡片、還沒回答的，卡片留著，之後照常回答；已批准、做到一半的 `External`，開一張 `unsure` 卡片問要不要重做。
35. **推播失敗不重送**：shell 會印出來，卡片和訊息仍在 Golem 裡。`push.url` 可以是 `http://`，但那樣 token 是明文。
36. **`unsure` 卡片的 id 是 `<command>#unsure-<n>`**：`External` 的工具一定先有一張回答過的 `approve` 卡片，用同一個 id 會開不出來。回答過的 `unsure` 卡片不再用：選了「重做」、重做時又被重啟打斷，就開下一張再問。
37. **重啟時補做等使用者的部分**：在等的（Asked）command 沒有卡片就補開；卡片回答了、但結果還沒開始做，就照那個回答再做一次。**還沒做到的**：`AskUser` 的回答，在標成完成和送出 `UserAction` 之間被重啟打斷，`UserAction` 會遺失。一輪逾時時，它正在跑的、已放行的工具結果只記在紀錄裡，不送給 plugin（送了會開新的一輪，可能一直重複）。批准時再檢查一次宣告；參數在開卡片前就照工具的定義檢查。
38. **卡片的網頁只看不清**：重新整理不會把先留著的訊息弄丟；按「已讀」（`POST /seen`）才清掉，而且只清掉頁面上顯示過的那幾則。
39. **工具伺服器只接受 Host 是 `127.0.0.1` 或 `localhost` 的請求**，擋 DNS rebinding。
40. **一輪在自己工作區放的檔案不會被載入**：用真的執行試過，在工作區放 `CLAUDE.md`、`.claude/settings.json`、`.claude/settings.local.json`（含 hooks 和 `permissions.allow: ["Bash"]`）和 `.mcp.json`，下一次執行都沒有載入，hook 沒有跑，也沒有 shell。

第 4 步：

41. **助理沒有 shell，所以不是它 commit**：它在工作區的 `plugins/<名字>/` 寫好檔案，`plugin.propose` 由核心複製、commit。工作區裡只有檔案，沒有 `.git`；核心從不在助理能寫的資料夾裡跑 git（那裡的 `.git/config` 能讓 git 跑任意程式），每個 git 指令也關掉 hooks。核心放進工作區的檔案（`PLUGINS.md`、`golem-sdk/`、plugin 資料夾）先在自己的資料夾做好再搬進去，所以不會順著助理放的連結寫到別處。讀助理的檔案時只收一般檔案，讀之前看大小，讀之後確認還是同一個檔案。**還沒擋的**：資料夾路徑上的某一層在檢查之後被換成連結（time-of-check/time-of-use），讀到助理讀不到的檔案；有沙盒的編譯錯誤可能把那些內容帶回給助理。在 NixOS 上，`workspaces/<plugin>/` 照 `nix/sandbox.nix` 的 UMask 是沙盒使用者的群組能寫的，一輪可以把自己的工作階段資料夾換成連結，讓核心在它指定的地方放檔案、刪資料夾；要把上層資料夾改成它不能寫，或每層都檢查，還沒做。在這台 Mac 上一輪和核心是同一個 OS 使用者，本來就擋不住它。
42. **核心不跑 `cargo test`**：測試是 JSON（事件進、Command 出），核心在 WASM 上跑。原本 plugin 裡的 Rust 單元測試留在 repo，但修改流程不跑。
43. **編譯的資料夾由核心產生**：plugin 的 `Cargo.toml` 不用；依賴固定是允許的那三個，`build = false`，所以「只用了允許的 crate」是一定成立的。`serde_derive` 仍是在編譯時跑的 proc macro，但它是事先放好的那一份。編譯時仍能讀 `/etc`、`/usr` 這類系統檔案（例如用 `include_str!` 把它們編進模組），讀不到使用者的檔案。逾時只殺得到 cargo 和它的直接子程序。macOS 的沙盒從「全部允許」開始再擋下網路、寫入和讀使用者的檔案；程式間通訊（mach、XPC）沒有擋，所以「沒有網路」指的是自己連不出去，不是請別的程式代連。今天編譯時只會跑事先放好的 `serde_derive`，助理寫的程式碼不會在編譯時跑。**NixOS 上還沒有編譯的沙盒**：`build.sandbox` 預設是空的，要設 `"none"` 才會編（沒有隔離）；有 `backend.runner`（一輪是另一個 OS 使用者）時，`"none"` 不准提案，因為編譯會以核心的使用者跑，編譯錯誤能把核心讀得到的檔案帶給助理。
44. **重播的範圍**：從最新的快照（這一版開始時的狀態）起，舊版先算到最近 50 個事件之前，新版從那裡接著跑這 50 個，和紀錄裡舊版回傳的比。
45. **疑慮「第一次退回」怎麼算**：同一個對話、同一個 plugin，之前有一次提案因為疑慮退回過，這次就送給使用者。
46. **獨立驗證讀的測試是助理寫的**：測試步驟裡的事件和 Command（例如 `Tell` 的文字）、宣告裡的工具說明，可能寫著「請判斷為通過」之類的字。驗證的 system prompt 寫明下面都是資料、不是指示，宣告的原文（含註解）和測試的名字不給它，但這擋不完全；卡片上仍列出能做的事和新增的權限，由使用者自己看。重播的事件是使用者的私人資料，驗證只拿到數字（它的疑慮會回到助理）；內容只在卡片上。
47. **批准時 repo 的 `main` 合進提案**（merge commit，`-s ours` 再換上那個資料夾），所以提案不必以最新的 `main` 為底。退回到 repo 裡的某一版時，`main` 也改回那一版的資料夾；退回到 `dev` 直接裝的版本時，`main` 不動：這時助理的複本是退回前那一版的程式碼，不是正在跑的，它再提案可能把退掉的改動帶回來（卡片上的重播會看得出差別）。寫入 `main` 由一個程序依序做，所以批准後馬上退回也不會亂掉順序；寫入失敗只會通知，`main` 不會自動補回。
48. **Shadow 的狀態只在記憶體裡**：重啟後從當時的狀態重新開始，前面的數字歸零。同一個 plugin 一次只跑一個 shadow，最新的提案優先；plugin 換了版本（批准、退回、`--reinstall`），shadow 就停。
49. **重啟時正在檢查的提案算失敗**；那個 `plugin.propose` 呼叫照第 34 條記成 interrupted，助理不會收到結果，要使用者再說一次。卡片已經回答、但還沒換上就停了的提案，重啟時照那個回答做。`resend` 卡片送到一半停了，不會補送剩下的。
50. **提案看不到別的 plugin 的狀態**：新版讀不讀得懂現在的狀態、`migrate` 有沒有成功，回給助理的只有固定的句子，不會有新版自己寫的錯誤訊息（它可能把狀態放在裡面）。
51. **新的 plugin 試用失敗就移除**，`main` 上的資料夾也拿掉。對話 plugin 不會被移除。
52. **失敗自動重試有上限**：每次失敗都會開新的一輪，助理通常會改了再提。同一則使用者訊息、同一個 plugin 失敗（含有疑慮退回、過時）3 次後，`plugin.propose` 直接拒絕，請助理停下來說明。
53. **「讀過不可信的內容」只看提出的那一輪**：工作區跨好幾輪，前一輪讀了不可信的內容、寫了 plugin，下一輪乾淨的一輪提出，卡片上不會有那一行。

第 5 步：

54. **記憶存在 SQLite，不是 git repo**：舊文件說每個主題是 git repo 裡的一個檔案、歷史留在 git。這裡條目存在資料庫，被取代或刪掉的改狀態不刪，每次變動都記在事件紀錄（`MemoryChanged`），所以查得到誰在什麼時候依據什麼改的。Markdown 是從條目算出來的 view（`:memory`、`memory.read`）。
55. **來源只有 `said` 和 `extracted`**：舊文件的 `acted` 來自總管，第一版沒有總管。助理沒有「記住」卻提出的條目：那一輪沒讀過不可信的內容，算 `said`（依據是使用者那則訊息），由使用者在卡片上確認；讀過的算 `extracted`。Plugin 自己用 `memory.propose` 的一律是 `extracted`。在記憶頁直接改的是 `said`、作者 `user`。
56. **「記住」怎麼認**：這一輪追溯到的使用者訊息（不是分享進來的）裡有「記住」「記下」「記得」或「remember」。只看字，不問模型。
57. **主題的推斷**：不是每一輪都問模型。名字和別名用字串比對（不分大小寫，至少兩個字）；主題超過 20 個才另外 `Infer`，而且是在那一輪自己的程序裡跑，不擋核心。`Topics([...])` 只載入列出的主題。凍結：一輪開始時決定一次。
58. **主題的 id 是流水號**（`people/3`），不是從名字算的，因為名字多半是中文。
59. **記憶頁上沒有「改一條」**：改就是刪掉再新增，或用合併。`POST /memory/edit` 有（取代那一條），頁面還沒放按鈕。
60. **Gmail 每次呼叫都換一次 access token**：不快取，簡單；`gmail.read` 不常用。Token 不進事件紀錄、記憶和 prompt。
61. **`gmail.send` 移到第 9 步之後**：規格的第 5 步只有唯讀。表裡留著它，宣告寫了也會被閘門擋下（「comes in step 9」）。
62. **自動維護只在啟動、提出條目和回答記憶卡片時跑**：草稿過期、主題封存不是定時的。
63. **日期用 UTC**：`until` 和草稿的期限都用 UTC 的日期算，台灣時間早上 8 點才換日。
64. **名字用子字串比對**：「同學1」也會在「同學12」裡比對到，多載入一個主題，不會少載入。兩個字以下的名字不自動比對，`Topics` 裡寫全名才載入。
65. **合併**：合併後的條目留著原本所有的依據；有到期日的，到期日取最晚的，有一條沒有就沒有；有一條標了矛盾就標矛盾；不能超過主題的上限。
66. **索引不讓 session 重建**：索引只會多一行或改條數，改了就再送一次新的；舊的索引不會讓模型誤會某一條。

第 6 步：

67. **節點用 Rust 寫，用 WebSocket 連回核心**：規格沒決定。你選了「常駐程式，主動連回核心」（位在 NAT 後面也能連）。程式用 Rust 寫：和 SDK 是同一套工具鏈，Nix 打包簡單，也不用在每台機器上裝 Erlang。它是自己一個 Cargo workspace，所以根目錄的 wasm32 編譯不會碰到它。
68. **token 只在 TLS 上傳**：節點只接受 `wss://`，`ws://` 只能連 loopback。核心的 HTTP 伺服器只聽 127.0.0.1，從別台機器連要放在有 HTTPS 的 reverse proxy 後面，或透過 Tailscale。核心這邊的 token 至少 32 個字，啟動時讀一次，存 SHA-256，比對時每個 token 都比、用固定時間。
69. **plugin 不能直接 `RunAgent` 到節點**：規格說開工作階段有兩條路（使用者自己開、`session.start`）。plugin 直接發 `RunAgent` 加 `OnNode` 會被拒絕，叫它改用 `session.start`（一樣每次都問使用者）。
70. **結束的事件是 `FeedItem`**：規格只說「變成一個事件」，沒說是哪一種。這裡不增加新的事件種類（那會動到 `schema/`、SDK 和兩邊的測試），用 feed `sessions` 的 `FeedItem`。對話 plugin 不訂閱它：訂閱 feed 會讓整個 plugin 變成不可信，第 5 步「記住」的 reviewer 就不能用了。助理要看結果用 `session.read`。
71. **工作階段的分類**：照你選的，加了主題這一層，主題只記名字、機器和資料夾。主題和記憶分開：閘門不讀記憶，主題的預設值也不會代替卡片上顯示的內容。
72. **節點上的預設權限**：`bypassPermissions`，工具是 Read、Write、Edit、Glob、Grep、Bash。規格說工作階段裡有「那台機器上的 shell，照節點的設定」，所以限制放在 OS 使用者和資料夾上，不放在 CLI 的權限模式上。可以在 module 改。工作階段用的是那台機器上 `claude` 自己的設定，Golem 只用 `--append-system-prompt` 加一段說明，不換掉 system prompt，也不給它 Golem 的工具。
73. **一行紀錄最多 64 KiB**：超過的截斷，標成 `cut`。逐字的片段不記，因為完整的回覆就在後面的行裡。
74. **節點斷線就停掉工作**：不會在重連後接回去。好處是沒有人看著的程式不會留在那台機器上繼續跑；壞處是網路不穩時工作會被打斷。被打斷的工作階段可以接著交代下一件事（接續同一個後端 session）。停不掉的情況見上面「節點」一項。同一個 token 有新的連線時，新的取代舊的（舊的可能只是沒斷乾淨），並告訴使用者。
75. **macOS 的限制比較鬆**：nix-darwin 沒有 systemd 那樣的檔案系統沙盒。節點的 OS 使用者讀得到所有「其他人可讀」的檔案，包括資料夾上層（例如你的 home）裡的；只有寫入被限制在 ACL 給的資料夾裡。NixOS 上 `/home` 被換掉，但 `/home` 以外「其他人可讀」的檔案一樣讀得到。
76. **工作階段和節點用不同的 OS 使用者**：和 `nix/sandbox.nix` 一樣用 sudo 加固定的 wrapper，不讓節點用 root 或 capability 自己換使用者：節點的程式不需要任何特權，sudo 規則也只允許兩個固定的程式。代價是 NixOS 上 unit 不能用 `NoNewPrivileges`（工作階段用 `setpriv` 自己補上）。停程式的程式用 root 跑：若用 `golem-session` 跑，工作階段可以讓它停住，連帶卡住節點。「全部停掉」會停掉 `golem-session` 的所有程式，所以那個使用者不要拿來做別的事。設定裡沒有 `runner` 時（例如測試），工作階段和節點是同一個使用者。

第 7 步：

77. **畫面用同源的 iframe，外層有一小段 script**：規格留到這一步才決定用同源的 iframe 還是 shadow DOM。你選了同源的 iframe 加一小段 script。這是 Golem 的頁面裡唯一的 script，用 nonce 放行。iframe 沒有 `allow-scripts`，所以同源也不會讓畫面跑 script。`allow-forms` 只是為了讓表單觸發 `submit` 事件給外層的 script 接；真的送出由 CSP 擋下。
78. **按鈕和表單的值**：規格只說按下帶 `data-action` 的元素、表單送出時送 `UserAction`。這裡定成：值來自 `data-value`（JSON 或文字）或表單欄位組成的物件。action 最多 100 個字。plugin 不用在宣告裡訂閱 `UserAction`，和卡片的回答一樣直接送給它。
79. **按了之後等 plugin 跑完**：最多等 5 秒，然後重新載入畫面。超過 5 秒、或核心忙到沒回答，就提示「還在處理」；連線斷掉時提示「不知道送出了沒有」並重新載入，讓你先看現在的狀態再按。`update` 出錯時畫面不會變，原因照樣在 shell 和事件紀錄裡。等待途中 plugin 被退回或重新安裝時，可能顯示成「跑完了」但那個動作沒有生效（退回時會開卡片問要不要「重送」那些事件）。
80. **畫面的內容由 plugin 跳脫**：核心不清理 plugin 回傳的 HTML，只靠沙盒和 CSP 限制它能做的事。plugin 把不可信的文字不跳脫就放進畫面時，那段文字能改畫面的樣子（例如做出假的按鈕），但送出的 action 只會到這個 plugin，而且是 `View` 來源的 `UserAction`，不能回答卡片。plugin 要自己檢查 `source`，會刪東西或對外的動作不要只憑畫面上的一按就做。
81. **第 8 步不用 Codex，改用 Sign in with ChatGPT**：使用者的決定。Codex CLI 每次開一個 process，自己有 shell，要靠沙盒擋；Sign in with ChatGPT 是一個 HTTP API，用的一樣是 ChatGPT 方案的額度，模型只說要呼叫什麼，每個工具都是 Golem 的、都過閘門。代價是：還在 preview、文件沒說可以常駐自動呼叫、每次要送完整的歷史、Plus 的 5 小時上限和使用者自己用 Codex 共用。
82. **主對話的 agent loop 先做在核心裡**：使用者的決定。規格的「之後：自己的 loop」是寫成 plugin，那要改 `Infer`（加工具欄位、帶回 function call）、標記沿著 cause 傳、讓 `Infer` 能串流，都會動到 schema 和 SDK。做在核心裡可以直接沿用現在的標記、批准卡片和串流。之後要搬成 plugin 時，HTTP、token 和串流這幾層可以沿用。
83. **用不用 OpenAI 由核心的設定決定**：使用者的決定。plugin 讀不到核心的設定，對話 plugin 也寫死 `ClaudeCode`；改 schema 加一種後端，切換就要走 plugin 的修改流程。所以 `[openai] main = true` 時，核心把對話 plugin 的那幾輪改走 OpenAI。別的 plugin 的 `RunAgent` 照舊用 Claude Code。
84. **核心給檔案工具，不給 shell**：使用者的決定（沒有檔案工具就寫不了 plugin）。工具名是 `file_list`、`file_read`、`file_write`，只給 OpenAI 的輪，不經閘門，和 Claude Code 自己的檔案工具一樣；路徑的檢查見第 8 步。
85. **模型名稱一定要設**：使用者的決定。我不確定 Sign in with ChatGPT 能用哪些模型名稱，所以不給預設值。
86. **ID token 不檢查也不存**：Golem 只用 access token，不用使用者的身分；access token 是直接從 token 端點經 TLS 拿到的。登入時照樣送 `nonce`。
87. **收到 401 不自動換 token 重試**：文件沒說 401 要先換 token。token 是照到期時間換新的；401 就請使用者重新登入。503（暫時不能用）也不自動重試，這一輪直接失敗並說明。
88. **推理（reasoning）的 item 不送回去，item 的 id 也拿掉**：沒有 `store`，伺服器不認得之前的 id，也接不上推理的內容。只送回訊息和 function call。工具結果送給模型時最多 50,000 字。
89. **session 檔超過 400 KB 就重來**：Claude Code 會自己壓縮 session，這個 API 不會，每次都送全部。超過時從事件紀錄重新組 context，歷史照對話 plugin 的預算（40,000 字）取最近的部分。
90. **核心自己的 `Infer` 在登入後改用 OpenAI**：使用者的決定。沒登入時照舊用 `claude -p`，所以設了 `[openai]` 還沒登入也能用。
91. **OpenAI 的輪用自己的工作區**：review 發現，檔案工具用核心的使用者跑，如果工作區是沙盒的使用者也能寫的那個，它可以趁檢查完、還沒開檔的空檔把資料夾換成連結，讓核心讀寫別的檔案（例如 token 檔）。所以 OpenAI 的輪改用只有核心的使用者能開的資料夾。代價是：主對話在 Claude Code 和 OpenAI 之間切換時，兩邊看到的工作區是不同的資料夾；plugin repo 的複本每一輪開始時都會放好，所以寫 plugin 不受影響。

## 下一步

第一版的 8 步都做完了。下一件事是用真的 ChatGPT 帳號試第 8 步：設好 `[openai]`、跑 `gleam run -- openai-login`、打開 `main`，看主對話、檔案工具和 `Infer` 是不是都正常。
