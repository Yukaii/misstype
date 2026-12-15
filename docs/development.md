# 開發、建置與發佈

這份文件收納原本放在 README 的開發者內容。使用者向的安裝與操作說明見 [README](../README.md)；開發循環與隱私原則見 [AGENTS.md](../AGENTS.md)。

## Git LFS

`Resources/word_model.bin`（詞模型，約 64 MB）放在 Git LFS。clone 前先裝好
git-lfs（`brew install git-lfs` 或發行版套件，再 `git lfs install`）；已經 clone
的話執行 `git lfs pull`。少了它，檔案只是一個幾百位元組的指標檔：核心會當成沒有
模型照常解碼，Linux 的 CMake 會略過它並警告，打包腳本（`build_and_run.sh`、
`script/linux/package_*.sh`、AUR 配方）則經 `script/require_lfs.sh` 直接失敗。
CI 只有發布工作會下載 LFS 物件（`release.yml` 的 Linux 與 macOS 打包），測試工作
不需要模型。較舊版本的模型仍是一般 blob，歷史沒有改寫。

## macOS 輸入法（建置與安裝）

macOS 輸入法以 SwiftPM InputMethodKit bundle 形式提供，建置階段引入經雜湊驗證的小麥注音詞庫資料。

```sh
# 建置本機架構的 Zig 核心動態庫（本機 Swift/UI 測試可加 MISSTYPE_ZIG_OPTIMIZE=Debug 加速；
# 不帶 MISSTYPE_MACOS_ARCH 時會建置發布用的通用雙架構版本）
MISSTYPE_MACOS_ARCH=native MISSTYPE_ZIG_OPTIMIZE=Debug ./script/zig/build_macos.sh

# 執行 Swift 單元測試（UI 端的 MisstypeMacKit；核心測試在 core-zig：cd core-zig && zig build test）
swift test

# 建置發布版本並打包 App Bundle（本機預設只編譯主機架構的 Zig 動態庫）
./script/build_and_run.sh --build-only

# 安裝至 ~/Library/Input Methods 並自動載入
./script/install_ime.sh
```

`install_ime.sh` and local `./script/build_and_run.sh` runs (without explicit
`--arch` in `SWIFT_BUILD_FLAGS`) default to `MISSTYPE_MACOS_ARCH=native`, so
local builds on Apple Silicon do not spend time compiling the Intel slice.
`script/zig/build_macos.sh` without `MISSTYPE_MACOS_ARCH=native` still builds
the universal library used by release packaging (both slices in one Zig graph
sharing `core-zig/.zig-cache`), and honors `MISSTYPE_ZIG_OPTIMIZE` (default
`ReleaseFast`).

本機開發只需單一 Zig 產物時，可以直接指定子步驟（預設 `zig build` 只建置
`MisstypeCAPI`、`misstypectl`、`misstype-dev`；`zig build all` 建置全部六個原生產物）：
`dev`、`ctl`、`capi`、`replay`、`bench-bin`、`parity`、`wasm`。`script/check.sh`
會自動合併同模式的 Zig 編譯並平行執行獨立檢查（除錯輸出可用 `--serial`），`--deep`
在未建置 macOS App Bundle 時也會自動從 `.cache/` 與 `Resources/` 準備 `MISSTYPE_RESOURCES`。

不經 IME 客戶端、直接用打包後的詞庫做解碼診斷（Zig 開發用 CLI）：

```sh
(cd core-zig && "$(../script/zig/bootstrap.sh)" build dev)
MISSTYPE_RESOURCES=dist/MisstypeIME.app/Contents/Resources \
    core-zig/zig-out/bin/misstype-dev --decode su3cl3
```

重現使用者回報的按鍵序列（`--show` 顯示每鍵後的組字區與游標）：
`dist/MisstypeIME.app/Contents/MacOS/MisstypeIME --session-trace 'su3cl3' --show`，或同樣參數的 `misstype-dev --session-trace`。

替換舊版時，安裝程式會把上一版備份於 `.cache/MisstypeIME-previous.app`。需要停用輸入法來源時：

```sh
swift run -c release MisstypeSourceTool disable
```

## 版本發布

推送 `v*` 標籤會觸發 `.github/workflows/release.yml`：跨平台測試、透過 `script/package_release.sh` 建置同時支援 Apple 晶片與 Intel 的通用版本，並在 GitHub Releases 發布 `Misstype-<version>.dmg`。本機也可執行 `./script/package_release.sh 0.2.0`。

簽署與公證由 GitHub Secrets 驅動（皆為選用）：

| Secret | 用途 |
| --- | --- |
| `MACOS_CERT_P12_BASE64`、`MACOS_CERT_PASSWORD` | Developer ID 應用程式憑證 |
| `NOTARY_KEY_P8_BASE64`、`NOTARY_KEY_ID`、`NOTARY_ISSUER_ID` | `notarytool` 使用的 App Store Connect API 金鑰 |

未配置時 DMG 採臨時簽署，在其他機器安裝後需手動解除隔離屬性：

```sh
xattr -dr com.apple.quarantine "/Library/Input Methods/MisstypeIME.app"
```

DMG 安裝器、Sparkle 自動更新與驗證狀態見 [打包、安裝程序與自動更新](release.md)。

## Linux（fcitx5）

```sh
# 在 Docker 開發容器中執行編譯與無頭測試
script/linux/dev.sh 'script/linux/build.sh && script/linux/test_fcitx5.sh'

# 全部層級（核心測試、C ABI、fcitx5 無頭測試）
script/linux/dev.sh 'bash script/linux/test_all.sh'
```

細節見 [Linux 移植計畫](linux-port.md) 與 [跨平台適配層規範](cross-platform.md)。

## 打字評估（模擬真實打字）

`tools/typing_eval.py` 用 seed 固定的「打字者」把整句合成句子打進真正的 Zig `Session`（`misstype-dev --session-batch`），再像人一樣看畫面用選字補救，按 Return 後比對送出的文字。它量的是使用者實際付出的成本，而不是單一層（解碼 top-1 見 `cursor_replay.py`、預覽穩定度見 `live_trace.py`、單鍵成本見 `mixed_latency.py`）。

```sh
(cd core-zig && zig build dev -Doptimize=ReleaseFast)   # Debug 的延遲不可比
python3 tools/typing_eval.py --baseline tools/baseline/typing_eval.json   # 與 baseline 比較（約 20 秒）
python3 tools/typing_eval.py --set dev --failures 10                      # 看需要補救的案例
python3 tools/typing_eval.py --bin <另一個 worktree>/core-zig/zig-out/bin/misstype-dev \
    --baseline tools/baseline/typing_eval.json                            # 比較兩個版本
```

- **語料**（`tools/eval/typing_corpus.tsv`）：約 560 句手寫合成句，依類別分層：日常、同音字、破音字、斷詞歧義、工作、數字、長句、標點、中英混打。`auto` 列依句子的 md5 分到 dev／holdout，作者無法挑選。句子不得取自 HPLT（`homophone.bin` 的訓練資料），否則同音字的數字會虛高。讀音由詞庫推導；推導錯時在第四欄手寫。
- **打字者**：`careful`、`average`、`toneless`、`partial-tones`、`sloppy`，差別在聲調習慣、每鍵錯誤率（1–7 %，鄰鍵替換、對調、漏打、多打）與當場用 Backspace 修掉的機率。`measured` 是從維護者一週的按鍵紀錄（`tools/keylog_calibrate.py`）校準的：聲調按每段決定（多數整段有聲調、約一成整段無聲調），約 0.9 % 的鍵是當場修掉的打錯，也會打到遠處的注音鍵；判斷解碼改動時先看它。中英混打有三種輸入方式：`shift-first`（先按 Shift）、`shift-after`（在注音模式打完英文才按 Shift）、`no-switch`（不切換，開 `--mixed-english`）。
- **對照組**：`clean`（打聲調）、`clean-toneless`（不打聲調）與 `clean-partial-tones`（逐音節以固定 seed 隨機省略 50 % 聲調）都不打錯字，所以它們的補救成本完全來自引擎。部分聲調對照組把音節切分歧義和 `partial-tones` 的按鍵／聲調錯誤分開量，不是人類習慣的實測。新增 persona 不改變既有 persona 的按鍵；它們各自有獨立的 seed。`clean` 的 `unreach_pct` 應為 0：不為 0 時，代表讀音推導錯了，或修正者的策略有漏洞，要先查清楚。
- **修正者**（`dev.zig` 的 `correct`）：在第一個錯字處，若整句候選在第一頁就直接選（`↓` 加選字鍵）；否則把詞游標往錯字方向移，在每一站讀候選，選出在該位置符合目標的最長詞（同頁用選字鍵，否則 `↓`／`↑` 再 `⏎`），最後按 `⏎` 走出游標並送出。每個鍵都是真實事件。`MISSTYPE_FIX_DEBUG=1` 會印出每一步。
- **指標**：`exact_pct`（不用選字就對）、`picks_100`（每百字選字次數，只計能修好的句子）、`fix_keys`（每句補救按鍵數）、`unreach_pct`（選字修不好、只能重打）、`space_lost`（只差在空白）、CER、KSPC、預覽變動步數、每鍵延遲。依 track × 句集、× persona、× 類別分組。
- **可重放**：打字者是開迴路，按鍵只由 (persona, 句子, seed) 決定；修正者是確定性的。所以兩次執行的差異只來自引擎。每個案例都存了按鍵序列，可以用 `misstype-dev --session-trace '<keys>' --show` 重放；`⇧` 是單獨輕按 Shift，`，。？！：` 是 Shift+標點，大寫字母是 Shift+該鍵。
- **流程**：在 dev 上找問題、調整，holdout 只用來確認。行為變更的 PR 跑 `--baseline` 並貼上 FEWER／MORE PICKS；有意的改善在同一個 PR 用 `--save tools/baseline/typing_eval.json` 更新 baseline（一個案例一行，diff 就是變動的案例）。`--fail-on-regression` 在任何案例要多選字，或任何組變差時以 1 結束。

- **學習**（`--learning clean,clean-toneless,...`）：每個 persona 用同一個 engine（`--session-batch --carry`）依序打 dev（首次）、再打一次 dev（重打）、再打 holdout（轉移），每一輪都和全新 engine 打同樣的按鍵比較。重打變少是「記住了」，轉移變少是「學到的能推廣」，轉移變多是「學習造成的副作用」。`--learned-out PATH` 會把 engine 學到的內容寫出來。

**限制**：persona 的參數是假設（熟練打字者約 1–3 % 按鍵出錯、多數當場修正），尚未用真實按鍵紀錄校準。打字者打字時不看預覽，只在打完後補救。修正者不會重打，也不會用 Shift+←／→ 標記詞。延遲受機器負載與平行數（`--jobs`）影響，只在同一台機器上比較。

2026-10-14 的 baseline（`5025cbc` 加上這份語料，2 seeds，6300 個案例）：

- **純中文**：`clean` 有 89.8 % 不用選字、每百字選 1.5 次；`clean-toneless` 只有 66.0 %、每百字選 **5.8 次**。不打聲調時的選字負擔幾乎全來自引擎（同音字、跨聲調的選擇），是最大的改善空間。依類別看，數字（6.2）、同音字（4.6）、工作（4.3）的每百字選字次數最高。
- **只能重打**：`clean-toneless` 有 1 %（例如 `gji` 被切成「說」而不是「是我」：選字無法重新切開音節）；其餘的只能重打都來自打字者沒發現的錯字。
- **中英混打**：`shift-first` 68.5 % 不用選字；`shift-after` 只有 19.9 %，而且 75 % 只能重打。原因是英文鍵已經轉成中文、按 Shift 時不會重讀；更糟的是，有時會連前面的中文也一起改成英文字母（`fu/3183email`）。`no-switch` 54.8 %，開頭小寫字母常被讀成注音（`iPhone` → `喔Phone`）。

## 離線解碼參數校準實驗

假設：現有詞頻／音韻模型的少數全域權重，能在開發集不同句子上穩定減少
選字，且不增加只能重打的句子。最小反證實驗固定九組設定：每詞成本
0.25／0.5／0.75，既有上下文三種權重一起乘 0.75／1／1.25。
不調個別字詞，不改修正成本，不使用既有 holdout 選參數。

同一句的所有 persona 和 seed 必須在同一折。每折只用其餘句子選設定，
再評估未參與選擇的句子；選擇時保護各 persona 的可修復率，以及無錯字
對照組的免選字率。同分偏好現有預設。既有開發句曾參與先前實驗，
所以這是校準穩定性檢查，不能宣稱是新盲測；結果成立後仍需獨立新資料。

```sh
python3 tools/calibrate_decoder.py --out .cache/decoder-calibration/report.json
# 中斷後重跑：只重用執行檔、詞庫、按鍵、persona 和工具雜湊都吻合的結果
python3 tools/calibrate_decoder.py --out .cache/decoder-calibration/report.json --resume
```

工具只跑純中文 dev，逐組串行執行真正的 Session，保留每鍵延遲與可重放的
按鍵；不讀寫個人學習檔、不改產品預設或打字 baseline。報告中的
`eligible_for_new_blind_test` 只代表開發集分折檢查通過，不代表可以出貨。
選擇順序是只能重打的案例數、選字總次數、退步案例數，再偏好接近現值。
選字只計可修復案例，所以各 persona 的可修復率另設保護條件。

2026-10-14 結果：145 句 × 8 persona × 2 seeds = 2,320 案例。
五折都選每詞成本 0.75、上下文維持原值；折外 18 個案例少選字、0 個多選字，
選字總次數 386 → 356，可修復率與無錯字對照組沒有退步。固定這個選擇後，
既有 holdout 3,584 案例（含中英混打）55 個少選字、19 個多選字，無聲調
對照組免選字率 69.8 → 68.5 %，並有兩個中英混打案例從可修復變成只能重打。
因此拒絕這次預設值調整，保持 0.5，沒有再用 holdout 挑另一組。
重現紀錄見 `tests/fixtures/word-penalty-calibration.md`。

下一個假設應針對一致的詞級機率與音韻修正成本，以及分數會改變搜尋範圍的
邊界來設計；先保留新獨立測試資料，再做帶平滑／回退的詞級模型實驗。

搜尋邊界反證實驗：額外的修正切分只在初輪沒有任何完整、零修正候選時
開啟，而不依初輪第一名決定。假設它能避免語言權重改變搜尋範圍，
又不增加現值 0.5 下的選字／重打成本。先跑既有 dev；若噪聲輸入
需要更多補救，拒絕此規則，不從 holdout 找另一個門檻。開發用開關
`MISSTYPE_REPAIR_REQUIRES_NO_CLEAN=1`，產品預設不變。

結果：固定每詞成本 0.75 的重現中，額外搜尋的「我先取消」消失，但排名仍是
「我想去洗澡」在「我先去洗澡」前。現值 0.5 的 dev 3,616 案例選字改善／
退步 0／0，可修復率與補救按鍵數不變，純中文預覽變動 1,772 → 1,792 步。
初輪與完整 baseline 比較的兩個補救按鍵差異，在相同批次順序的成對重跑中
消失，不能歸因於此門檻。因沒有最終成本改善，只保留停用的開發消融開關。
新外部評估定義已先封存於
`tools/eval/external_v1.json`，重建方法與限制見
[offline-evaluation.md](offline-evaluation.md)；這輪不使用其解碼結果。

## 詞級模型原型（尚未採用）

假設：在同一份詞庫分詞後，用包含所有詞對的完整計數建立帶絕對折扣與
unigram 回退的條件機率，在 Zig 的詞路徑搜尋內插分數，可減少無聲調選字。
既有同音 bigram 只存有歧義詞對且刪掉低次數項，不能直接當完整機率模型。
最小實驗使用四個已快取、雜湊固定的 HPLT 分片，各取前 10,000 文件。
固定折扣 0.75、unigram 加一平滑；只在 dev 比較內插權重 0.1／0.25／0.5，
保留音韻修正成本、每詞成本 0.5 與原搜尋門檻。新模型啟用時取代後段 PMI
加分，避免上下文重複計分。未載入或權重 0 時輸出必須保持一致。
模型固定且 dev 有收益、不降低無錯字對照組或可修復率後，才看封存外部集。
若 dev 不成立，拒絕原型，保持封存資料未使用。

結果與限制見 [offline-word-model.md](offline-word-model.md)：權重 0.5 有
252 個選字改善、57 個退步，無聲調正確率提高，但部分聲調錯字組可修復率
下降，未採用。外部 200 句未解碼；正式預設與 baseline 保持不變。

## JSONL 軌跡與觸控量測

最初的 Python 原型已於 2026-11-11 退役；觸控解碼與軌跡重放都走 Zig 核心（`misstype-dev`），工具共用 `tools/misstype_dev.py`。

```sh
(cd core-zig && "$(../script/zig/bootstrap.sh)" build dev)
python3 tools/bench.py                                   # tests/fixtures/*.jsonl 全部重放並比對
python3 tools/replay.py tests/fixtures/touch-ni-hao.jsonl
python3 tools/noise.py --seeds 20                        # 觸控抖動掃描：touch / keyboard / exact
core-zig/zig-out/bin/misstype-dev --touch "l:0.5,0.8 r:0.88,0.23 l:0.7,0.1"
```

測試軌跡使用 JSONL，能獨立於最終介面或硬體紀錄、遮蔽、比對與重放。可重放的詞組案例在 `tests/fixtures/`；按鍵軌跡經過真正的 `Session`，觸控軌跡經過格狀觸控解碼器（按鍵碼的轉換見 `tools/misstype_dev.py`）。

### 詞模型 Session 修復可達性實驗（2026-10-14）

假設：Session 的穩定前綴鎖定與游標詞候選使用不同的修復集合，使完整
解碼已有的詞無法在手動補救時出現。先以 `ej tk c96ao6x96` 的純合成反例
比較 Session 的整句／各游標列表與完整解碼，再建立不依賴大型模型的
最小詞庫測試。修正必須保留原始按鍵、音韻成本、明確選字鎖定與無錯字
對照結果；只在原先模型與權重 0.5 上成對重跑 dev，不再尋找新參數。
外部 200 句保持未使用。若原因在評估工具，修正評估而非更改產品規則。


結果：原始輸入與修復後字典讀音的選字鎖定 key 不一致；修正查找後，
正式預設 7,200 案例 FIXED 11／BROKEN 0，並更新 baseline。模型仍在
部分聲調錯字組多一個不可修復案例（42 → 43），未採用；外部資料未使用。
詳細驗證、反例及 replay 更新見 [repair-pick.md](repair-pick.md)。


### 部分聲調切分反例的標點選單檢查（2026-10-14）

先前「我遲到了 → 握到了」可能是候選切分失去補救路徑的判斷，已被
逐鍵重放反證：句號後的列表是標點選單，Esc 關閉後整句正確候選仍在
第一頁。假設是模擬修正者漏掉了這個可用操作，而不是 Zig 切分丟失。
最小實驗用不依賴模型的合成詞庫，讓 `jit42l4xk7。` 顯示「握到了。」
且整句列表另有「我遲到了。」；修正者必須關閉標點選單，再用原有的
整句選字規則補救。按鍵全是 Session 真實事件，Esc 計入補救成本。
只修改開發 CLI 的模擬修正者，固定模型 0.5 與同批 dev，另重算原預設
7,200 個案例；首選文字應不變。封存外部集保持未使用。


結果：確認是標點選單遮住整句列表；修正者關選單後能選回四音節候選。
原預設 7,200 案例首選／最終文字不變（FIXED 0／BROKEN 0），補救按鍵
淨減 77。固定模型 0.5 的部分聲調錯字組不可修復數為 42，與原預設相同，
dev 守門通過。修正 protocol 已記錄為 `punctuation-escape-v1`；外部資料
仍未使用。重現與可比性限制見 [punctuation-correction.md](punctuation-correction.md)。


### 網頁可用的稀疏詞模型（2026-10-14）

假設：原型的大部分低頻詞對可以回退至 unigram，只保留固定的 50,000／
200,000 個最高計數詞對，並以 32-bit 機率及詞 ID 存表，可把約 170 MB
縮成 5 MB 以下，同時保留 dev 的實際選字收益。它是有損剪枝，不是假設
壓縮一定不掉品質。保留原 unigram、BOS/EOS/UNK，剪掉的機率質量全部
回退，條件分布仍須正規化；同時計算 gzip 下載量、native 峰值 RSS 與
WASM linear-memory 高水位。權重固定 0.5，基準含 PR #83 的現有小表。
只比較已固定的兩個容量，不以外部 200 句找剪枝或權重參數。產品預設
維持現有小表，新增網頁載入能力是明確選用的實驗。


稀疏完整模型的 50k／200k 容量均未通過 dev 守門。依「極小、快、可攜」
的取捨需求，再以 PR #83 相同、已釘選來源與 export 參數建立固定 50k／
100k 重排表（0.4／0.8 MB），加上無上下文表作下限。這是另一個事先固定
的容量比較，沒有新權重或新評估句子；不把縮小後的減損隱藏成總平均收益。

結果：0.4／0.8 MB PMI 表保留無表→現有表約 72%／78% 的首選增益，
但仍未通過替換現有 2.4 MB 表的守門。完整 LM 的收益成本太高，固定稀疏
LM 也未通過。保留預設；實作包含格式正規化驗證、明確選用的 WASM
載入與 fallback、native／WASM paired framework。數據、資源 hash、
記憶體定義與重跑指令見 [lightweight-models.md](lightweight-models.md)。

### 詞典索引的生命週期量測（2026-10-14）

假設：英文 symmetric-delete 索引建置時的逐詞去重表、重複變體與
輸入順序陣列滯留長期 arena，造成可避免的記憶體占用。最小實驗只把
建置暫存放到可重用／釋放的 scratch，索引新 key 才複製到長期 arena。
不刪詞、不改 fuzzy 規則或候選順序。先固定 baseline binary／WASM，
分開量測中文無 override、中文含 toneless override、英文的 arena 容量、
native 峰值 RSS 與建置時間；再重放固定 384 案例量 key latency／WASM
高水位，並用既有完整打字 baseline 與 golden 驗證行為一致。
封存外部集不使用；browser-WASI 容量不當成瀏覽器 RSS。


結果：7,200 個打字案例逐案 0 差異，四組 replay golden、parity 與
WASM 測試一致。英文索引建置的 native 峰值 RSS 106.8 → 92.0 MiB；
含英文的 typing batch 峰值 209.7 → 189.2 MiB，中文 batch 167.2 →
153.5 MiB（開發 CLI 預載英文）。WASM 載入英文後 linear memory
224.5 → 189.7 MB，打完 384 案例 273.7 → 237.8 MB，native 首選
mismatch 0。中文詞庫數值不變。代價是每個新 key 多複製一次：native
英文建置中位數 46.9 → 49.0 ms（交錯 15 次）；key latency 不變。WASM
計時在高負載主機上離群值超過差距，未能判定。`arena_bytes` 是幾何成長
的 arena 節點大小總和，英文反而 153.9 → 173.3 MB，不能當節省量。
剩餘大宗是 posting 清單：333k 筆 posting 配了 2.67M 槽，約 8 倍。
固定結果在 `tools/eval/index_memory_v1.json`；重跑：
`zig build -Doptimize=ReleaseFast install index-memory` 後執行
`python3 tools/index_memory_eval.py --probe … --dev … --out … [--baseline …]`
與 `node tools/wasm_model_eval.mjs <out> --baseline-only --wasm=<wasm>`。

### 英文 posting 精確配置（2026-10-14）

假設：英文刪字索引剩下的大宗是 posting 清單的預留容量；333k 筆
posting 配了 2.67M 槽，因為多數 key 只有一個詞卻各預配 8 槽。最小
實驗改成兩段建置：先計數，再把全部 posting 依原詞序填入單一連續陣列，
map 值改為 `(start, len)`。WASM linear memory 不會縮，故不採「先成長
再壓實」，避免建置尖峰留在高水位。不改 key、詞序或 fuzzy 規則；同一
key 的 posting 順序不變，所以候選應逐案一致。以上一個 commit 為
baseline，重用 `index_memory_eval.py` 的 native RSS／7,200 案例／
384 案例延遲與 WASM 高水位；建置多一次變體列舉，預期初始化略慢。

結果：7,200 案例 0 差異，四組 replay golden、parity、decode 與 WASM
測試一致。posting 槽數 2.67M → 333,281（= 筆數）。英文索引 native
峰值 RSS 92.0 → 39.4 MiB；typing batch 峰值中文 153.5 → 101.8、
混打 189.2 → 138.3 MiB；key latency 不變。WASM 載入英文後 linear
memory 189.7 → 156.0 MB，打完 384 案例 237.8 → 204.2 MB，首選
mismatch 0；wasm32 指標只有 4 bytes，省下比例小於 native。代價是
變體列舉兩次：native 英文建置中位數 48.4 → 52.3 ms（交錯 15 次）。
固定結果在 `tools/eval/index_memory_v2.json`。

下一個記憶體候選（未實作）：中文詞典是所有使用者都付的底座（native
arena 約 59 MB、WASM 初始化約 98 MB，英文預設不開時亦然）；112,439
個詞條配了 587,270 個槽，約 5 倍，疑似同樣是可成長清單的預留容量。
英文 posting 改存 4-byte 詞 ID 預估只再省數 MiB，優先度較低。目前
優先處理無聲調／部分聲調的組字成功率，此項延後。

### 同音詞表移入搜尋（2026-10-14）

觀察：dev 無錯字無聲調 145 句錯 33 句。24 句的正解在 16 個候選內
（第 2–8 名），6 句不在清單，3 句是解碼正確但 Session 顯示錯
（`tools/toneless_failures.py`）。表內
已有「打→給」+1.75、「帶→傘」+3.25、「把→錢包」+2.25，仍未選對：
事後重排只看最終清單；正解換了切分（再打｜給、我把｜錢包）時，屬
`toneless_segments` 類，權重 0.4，且查到的字對不同；每節點只取 4 詞，
「傘」在搜尋中就被剪掉。

假設：現有 2.4 MB 表若在搜尋中對每個詞加 `w × bonus(前一詞, 詞)`，
剪枝與切分會考慮上下文，可救回部分「在清單內」的句子；記憶體零增加。
啟用時停用事後重排，避免重複計分；權重 0 輸出逐位元不變。事先固定
w = 0.5／1.0，不再搜尋。只看 dev（全部 persona），守門同前：任何
track／persona 的不可修復數不增加，clean persona 首選不減；holdout
只在固定候選後確認一次。單字節點 4 詞上限不改（另一個實驗）。

結果：否定，未採用。w=0 時 dev 7,200 案例逐案一致。w=0.5 整體首選
2445 → 2465，但中文無錯字無聲調 224 → 222；w=1.0 不可修復 665 → 639，
無錯字無聲調卻 224 → 218，兩者均未過守門。w=1.0 在該組救回 5 句
（遲到、再打給、再仔細、事情、部分），弄壞 10 句，幾乎都是把真詞拆成
有表項的單字：手機→手極、回報→會抱、有空→有恐、下雨→下於、打球→
大求。表只收有同音詞的詞對，覆蓋有選擇性；搜尋中的絕對加分偏好多個
可查字對的切分。事後重排只比較同一類候選的差值，正好抵銷這個偏差。
在搜尋中用上下文需要覆蓋均勻、有回退的模型。保留預設關閉的開發開關
`MISSTYPE_HOMOPHONE_IN_SEARCH`；holdout 未使用。

### 無聲調失敗分類與下一步（2026-10-14）

對象：主要使用者以無聲調為主、偶爾順手加聲調（同 iOS 注音），混打
只多一個 Shift，故優先改善無聲調／部分聲調的首選，記憶體與混打延後。

分類（dev、中文、`clean-toneless`，145 句錯 33 句；
`python3 tools/toneless_failures.py RUN --bin BIN [--other RUN2]`）：

| 類型 | 句數 | 例 |
|---|---:|---|
| 排序：正解在候選第 2–8 名 | 24 | 而十五歲、再達給你、看電影把、黨籍、城市 |
| 剪枝：正解不在 16 個候選內 | 6 | 帶三（每節點 4 詞上限）、床邊、他是 |
| Session：整句解碼正確，逐鍵輸入錯 | 3 | 請吧會議記錄、處過濾性、事請 |

完整詞級模型（`pilot.bin`，0.5）在這 33 句救回 12 句，另弄壞 6 句原本
正確的（喝→和、排隊→派對、說得→說的）；剩下多為單字按字頻選（打給、
帶傘、句尾吧），以及需要語意才能分的詞（窗邊／床邊、程式／城市、
它／他、部分／部份）。現有表已含「打→給」等字對，但事後重排受切分
與清單限制，移入搜尋又會偏好拆詞（見上節），故不再調整此表。

Session 類型：前文在輸入途中短暫翻錯，接著被「沉澱」成字元層級自動
鎖定（距結尾 3 音節以上），後文提供證據時已無法改回。例：「出國」在
第 16 鍵正確、第 18 鍵翻成「處過濾」後固定。這不需模型或記憶體，可寫
成 fixture。決策：下一步調查鎖定時機與條件，判斷是調整鎖定條件，或
允許後文的強證據推翻自動鎖定（明確選字的鎖定不變）。

使用者字典：匯入詞每個權重 0，高於所有內建詞；成語的無聲調讀音與
常用說法相同時，即使輸入完全正確也會勝出。大量匯入應給較低權重。
讓使用者選擇字典來源是另一個產品議題（授權、下載、預設），暫不處理。

### 單字詞延後沉澱（2026-10-14）

觀察：上節 3 句 Session 類型都同一模式。逐鍵重放（`--session-trace
--show`、`--decode --align`）顯示，途中的錯誤切分把雙字詞拆成單字詞，
該單字在剛好距結尾 3 音節時被沉澱成鎖定，後文再也改不回：

| 句子 | 沉澱的鍵 | 當時首選 | 被鎖的單字 |
|---|---:|---|---|
| 明年打算出國旅行 | 20 | 明年打算處｜過濾｜戲 | 處 |
| 請把會議記錄傳給大家 | 11 | 請｜吧｜會｜以及 | 吧 |
| 這件事情很重要 | 15 | 這件事｜請｜很｜重｜一 | 請 |

`--decode` 整句加 `--lock='0#@4=處'` 只剩「處過濾性」，確認是鎖定所致。
字元層級鎖定（而非詞層級）是為了讓「這」之後能併成「這部」；但單字
本身換掉時，字元鎖定一樣擋住。

假設：單字詞是途中錯誤切分最常留下的單位；只讓單字詞多等一個音節
（距結尾 4 音節才沉澱，多字詞維持 3），能救回這類句子，且不讓其他
persona 變差。開發開關 `MISSTYPE_SETTLE_SINGLE_EXTRA=N`（單字詞距離
3+N），0 時輸出逐位元不變。事先固定 N = 1、2，不再搜尋；兩者都過
守門時取 1（改動較小）。只看 dev（全部 persona）。守門：任何
track／persona 的不可修復數不增加，clean persona 首選不減，
`clean-toneless` 首選增加；另報預覽變動步數與每鍵延遲（沉澱本來是
為了讓清單只在游標附近變化）。holdout 只在固定候選後確認一次。

結果：採用 N = 1（`settle_single_extra` 預設 1；設 0 回到舊規則）。
dev 上 N = 0 與前一版 3,616 案例逐案一致。N = 1 與 N = 2 的首選數完全
相同，依事先約定取 1。dev（N = 0 → 1，每組 290 案例）：

| persona | 首選 | 救回／弄壞 |
|---|---|---:|
| clean-toneless | 224 → 230 | 6／0 |
| clean-partial-tones | 242 → 247 | 5／0 |
| toneless | 188 → 192 | 4／0 |
| sloppy | 125 → 129 | 4／0 |
| partial-tones | 199 → 201 | 2／0 |
| clean、careful | 不變 | 2／2 |
| average | 227 → 226 | 0／1 |

任何 persona 的不可修復數都沒有增加，守門通過。上表三句之外，另救回
「請確認合約內容」（含有聲調的 persona）與「加班到十一點才回家」。弄壞的
都是「需要再仔細」→「在仔細」：整句 `--decode` 本來就把「在」排第一，
舊規則是靠途中的「再」先被沉澱才對。這是排序問題，舊規則只是剛好把它
蓋住。holdout 確認一次：救回 7（全是「再打電話給我」）、弄壞 0，
`sloppy` 不可修復 135 → 134。與 committed baseline 比（dev + holdout +
混打）：FEWER PICKS 59、MORE PICKS 6；dev 每句補救鍵 1.15 → 0.86。

代價：單字詞多晚一個音節沉澱，清單也就多一個音節會列出舊文字的變體
（golden replay：4 音節時「請告訴我」的清單多了「情告訴我」「輕告訴我」）。
這正是當初加沉澱要避免的情形，但只延長一個音節。預覽變動步數 dev
1772 → 1824（+3 %）。延遲：在負載約 9 的機器上交替跑兩輪，p95 都在
5.0–5.5 ms，看不出差別；最大值 N = 1 兩輪都較高（89／101 vs 69／81 ms），
可能是鎖定較少時長句的搜尋限制較鬆。全為離線解碼。
`tests/golden/replay_400_1.txt.gz` 已重新產生；變動都來自清單順序改變後
腳本按到不同的選字索引。

### 遞交時重新決定沉澱（2026-12-15）

上面「允許後文的強證據推翻自動鎖定」的決定在 accuracy series Part 15 實作
（`Session.revisedCommit`，lab notebook 2026-12-15）。打字途中預覽照舊沉澱、
不跳動；按 Return（或其他遞交）時，若沒有任何選字、鎖定、開啟的清單或
游標，且沒有生注音尾巴或英文讀法，就把正在打的這一段解除沉澱後重解一次，
新讀法比畫面上的文字高出 `Lexicon.commit_revise_margin`（1.0 nat）才採用；
畫面文字不在新清單裡時視為搜尋假象，不改。較早的段落（被標點、空白或
英文隔開）的沉澱不動。開發開關：`MISSTYPE_COMMIT_REVISE_MARGIN=inf` 關閉，
`MISSTYPE_NO_SETTLE` 完全不沉澱（只供量測）。

量測（含聲調 dev，app 設定，Return 不選字）：4,274 句完全正確 3,781 →
3,793（+14／−2）；門檻只在 dev-A 上選（目標 救回 − 2 × 弄壞），dev-B 只確認
一次（+1／−0）。代價：被改的句子遞交時與畫面不同，使用者沒看過新文字。
`typing_eval`（無詞模型的 baseline 設定）因此多一句不可修復（部分聲調的
「老師說明天要考試」遞交成「老實說…」）；有詞模型時少選一次字、沒有多選。

### 語料擴充（2026-10-14）

原本每個句集只有約 145 句中文，一句就佔 0.7 個百分點；單字詞延後沉澱
的改善只差 4–6 句，接近雜訊。新增 210 句 `auto` 句（聊天短回覆、工作與
技術用語、斷詞、同音字、破音字、長句、標點、數字、20 句中英混打），偏向
實際使用時常打的內容，全部在任何解碼器執行**之前**寫好並固定；只檢查
詞庫推導的讀音（還你 ㄏㄨㄢˊ、數到 ㄕㄨˇ、一下 ㄧ 手寫在第四欄）。中文句
集變成 dev 235／holdout 249 句。

引擎沒有改動：與舊 baseline 比較，舊案例沒有任何 FIXED／BROKEN，選字次數
也沒有變化。新句子明顯比較難，`clean-toneless` 不用選字的比例：

| 句子 | dev | holdout |
| --- | --- | --- |
| 舊句 | 79.3 % | 70.5 % |
| 新句 | 67.8 % | 65.0 % |

舊 dev 比舊 holdout 高 9 個百分點、比新句高 12 個百分點，表示之前的調整
有一部分貼合了舊 dev。之後的數字一律用新 baseline；新句
還沒有用來調整過。

詞庫缺口（未處理）：「垃圾」只有 ㄌㄜˋ ㄙㄜˋ，打 ㄌㄚ ㄐㄧ 打不出來，所以
沒有放進語料。

### 下一步（2026-10-14 暫停點）

先實際使用幾天，觀察單字詞延後沉澱的代價（清單多一個音節列出舊文字的
變體）是否可接受。之後依序：

0. 用擴充後的語料重跑 `toneless_failures.py`：下面的句數來自舊 dev。
1. 剪枝：無聲調 dev 6 句的正解在搜尋中就被剪掉（帶三：每節點 4 詞上限
   `decode_entries_per_node`）。先寫假設，事先固定上限候選值，量首選、
   延遲與記憶體。
2. 排序：24 句正解在第 2–8 名，多為單字依字頻選（打給、帶傘、句尾吧）
   與「再／在」這類需要後文的字；上下文需覆蓋均勻、有回退的模型
   （同音詞表移入搜尋已否定）。
3. 延後（已記錄，暫不做）：中文詞庫記憶體鬆弛、英文 posting 改 4 位元組
   詞 ID、讓使用者選擇字典來源、typing_eval 加入使用者字典 × 修復強度
   情境。
