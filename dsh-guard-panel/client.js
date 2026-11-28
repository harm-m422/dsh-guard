// dsh-guard-panel — Client half: the「guard · 备份 / guard · Backups」section in Settings.
//
// Everything here is a view onto the host half (/dsh-guard/*), which in turn only
// shells out to `dsh-guard backup … --json`. The panel never touches the backup
// directory, so it cannot disagree with the CLI about what is on disk.
//
// The one hard rule: this section must never blank the Settings page. Three nets,
// outermost last — every action and fetch is caught, the render body is caught,
// and an ErrorBoundary catches anything a child still throws.
//
// 文案跟着宿主语言走：中文/英文两套字典（MESSAGES），检测顺序是
// require("@deepseek-ai/dsh-client-locale") → ctx.locale → navigator.language → 英文。
window.__ModuleLoader__.load({
	id: "dsh-guard-panel",
	factory: (require) => {
		var module = { exports: {} };
		var exports = module.exports;
		Object.defineProperty(exports, Symbol.toStringTag, { value: "Module" });
		var inject = ["slots"];
		var React = require("react");
		var h = React.createElement;

		var API = "/dsh-guard";
		var ROOT_ID = "dsh-guard-backup-root";
		var DIM = "var(--dsw-alias-label-tertiary, #8a8a92)";
		var TEXT = "var(--dsw-alias-label-primary, #1a1a1a)";
		var BORDER = "var(--dsw-alias-border-l3, rgba(127,127,127,0.35))";
		var BG = "var(--dsw-alias-bg-layer-1, #fff)";
		var ACCENT = "var(--dsw-alias-state-business-primary, #4a7dff)";
		var WARN = "var(--dsw-alias-state-warning-primary, #b36b00)";
		var BAD = "var(--dsw-alias-state-error-primary, #c0392b)";
		var OK = "var(--dsw-alias-state-success-primary, #1d8a4e)";

		var MONO = "ui-monospace, SFMono-Regular, Menlo, monospace";
		var GRID = "minmax(0,1.5fr) minmax(0,1fr) 76px 60px 72px";

		// 面板拿到的客户端 ctx：apply 时记下来，目录选择器、locale 服务都从这里取。
		var PLUGIN_CTX = null;

		// ── 文案 ────────────────────────────────────────────────────────────────
		// 所有可见文字只从这里取；中文保持原来的效果，英文按宿主界面的语气写。
		var MESSAGES = {
			zh: {
				title: "guard · 备份",
				cliOk: "CLI 可用",
				cliListDown: "CLI 读不到列表",
				snapshotsOne: "{n} 张快照",
				snapshotsMany: "{n} 张快照",
				selected: "已选 {id}",
				selectHint: "点一行选中",
				loadingSnapshots: "读取快照…",
				emptySnapshots: "还没有任何快照。点「现在备份」建第一张——第一张约 100 MB（profiles + sessions），之后只增改动部分。",
				colTime: "时间",
				colReason: "原因",
				colSize: "大小",
				colStatus: "状态",
				colCreds: "密钥",
				noId: "（CLI 没给 id）",
				secretBadge: "含凭据",
				secretTip: "此快照包含 .credentials.yaml（登录凭据）。不想要就关掉下面的「包含登录凭据」再备份。",
				reasonManual: "手动",
				reasonAuto: "自动",
				reasonPreRestore: "恢复前",
				reasonPreUpgrade: "升级前",
				statusOk: "正常",
				statusUnknown: "未校验",
				statusBad: "疑似损坏",
				planUnknown: "改动文件数未知（CLI 没报）",
				planTotalOne: "将改动 {n} 个文件",
				planTotalMany: "将改动 {n} 个文件",
				planDetail: "（新增 {a} · 改动 {c} · 删除 {d}）",
				planItem: "{name}：新增 {a}，改动 {c}，删除 {d}",
				previewTitle: "恢复预览（还没动磁盘）",
				previewLine: "快照 {id} — {count}。",
				previewNote: "确认后会先把当前内容移到 $DSH_HOME/guard/pre-restore-<时间>/（不删），再写入。",
				restoreConfirm: "确认执行恢复",
				cancel: "取消",
				create: "现在备份",
				creating: "备份中…",
				verify: "校验选中",
				verifying: "校验中…",
				delete: "删除选中",
				deleting: "删除中…",
				restore: "恢复选中",
				previewing: "预览中…",
				refresh: "刷新",
				missingTitle: "guard 还没装",
				missingBody1: "这个面板只是 dsh-guard 的窗口，没有 CLI 就什么也读不到、也什么都做不了。",
				missingNext: "让帮你维护这台机器的人运行 dsh-guard 仓库里的 install.sh（Windows 走 windows\\dsh-guard.ps1），装好后点下面的「刷新」。",
				missingBody2: "自己装也行：把 dsh-guard 的可执行文件放进 ~/.local/bin/dsh-guard，或用环境变量 DSH_GUARD_BIN 指过去。",
				errorTitle: "这个面板出了个错，但设置页没事",
				policy1: "删除只是移到 trash/，可以找回；恢复前会自动把当前内容存到 pre-restore-<时间>/。",
				policy2: "默认保留最近 7 份；定时备份由 install.sh --timer 安装（无变化会跳过）",
				noteReadFail: "读不到快照：{detail}",
				noteParseFail: "列表解析失败：{detail}",
				noteReadNotSent: "读取没有发出去：{detail}",
				noteActFail: "处理结果时出错：{detail}",
				noteActNotSent: "操作没有发出去：{detail}",
				createDone: "备份完成",
				createDetailOne: "（{files} 个文件，{size}）",
				createDetailMany: "（{files} 个文件，{size}）",
				colon: "：",
				createSkipped: "这次没建快照：{why}（要强建可以清掉间隔或改 DSH_BACKUP_MIN_HOURS）",
				verifyOk: "校验通过：{id}",
				verifyBad: "校验没通过或者 CLI 没给结论：{id}",
				deleteConfirm: "删除快照 {id}？\n\n它只是被移到 trash/，不物理删除，但恢复时不会再用到它。",
				deleteDone: "已移到 trash/：{id}",
				previewSame: "预览完成 —— 目标已经和这份备份一致，没有文件要改。",
				previewOk: "预览完成 —— 还没动磁盘，确认后才会写。",
				restoreConfirmAsk: "真的用 {id} 覆盖当前内容？\n\n会先把当前内容移到 pre-restore 目录（不删），然后写入。",
				restoreDone: "恢复完成。",
				restorePre: "当前内容已放到 {path}（没删）。",
				restoreRestart: "建议重启 harness 让它读新配置。",
				restoreCancelled: "已取消，磁盘没动。",
				askReason: "这次备份的原因？（留空 = manual）",
				locationPrefix: "位置：",
				locationLabelShort: "位置",
				locShort: "点「打开目录」查看；「更改」只影响之后的备份。",
				secretsShort: "把 .credentials.yaml（登录凭据）一起备份；关掉后下一次备份起生效。",
				secretShort: "此快照包含 .credentials.yaml（登录凭据）。",
				policyShort: "删除只进 trash/ 可找回；恢复前自动留 pre-restore；默认保留 7 份。",
				locationHint: "备份就存在这个目录里，点「打开目录」能在文件管理器里看到；想换地方点「更改」——只影响之后的备份，已有快照留在原处。",
				rootLoading: "读取中…",
				rootUnknown: "未知",
				reveal: "打开目录",
				revealOpened: "已在文件管理器打开：{path}",
				revealDone: "已在文件管理器打开",
				revealFail: "打不开目录：{detail}",
				copyPath: "复制路径",
				change: "更改",
				copyOk: "路径已复制",
				copySelected: "复制失败，已选中路径——按 Ctrl+C 复制",
				copyFail: "复制失败，请手动选中路径复制",
				settingLabel: "存储位置",
				settingPlaceholder: "备份目录的绝对路径",
				chooseDir: "选择目录",
				save: "保存",
				saving: "保存中…",
				saveOk: "存储位置已保存：{path}",
				saveFail: "保存失败：{detail}",
				saveEmpty: "先填一个目录",
				configHint: "只改后续备份的位置，已有快照留在原处；需要迁移的话请手动把旧目录搬过去。",
				pickFail: "选择目录失败：{detail}",
				secretsLabel: "包含登录凭据",
				secretsHint: "默认把登录凭据（.credentials.yaml）一起备份，这样恢复后还能直接登录；不想让凭据进备份就关掉，下一次备份起生效，已有快照不受影响。",
				secretsToggleTip: "把 .credentials.yaml（登录凭据）一起放进快照。",
				secretsOnNote: "已开启：下一次备份起生效，已有快照不受影响。",
				secretsOffNote: "已关闭：下一次备份起生效，已有快照不受影响。",
				noteConfigFail: "读不到配置：{detail}",
				configMissing: "服务端没有返回配置",
				noNetwork: "请求没有发出去（网络或服务端不可达）"
			},
			en: {
				title: "guard · Backups",
				cliOk: "CLI available",
				cliListDown: "CLI list unavailable",
				snapshotsOne: "{n} snapshot",
				snapshotsMany: "{n} snapshots",
				selected: "selected {id}",
				selectHint: "click a row to select",
				loadingSnapshots: "Loading snapshots…",
				emptySnapshots: "No snapshots yet. Click “Back up now” to create the first one — about 100 MB (profiles + sessions), with only the changes added after that.",
				colTime: "Time",
				colReason: "Reason",
				colSize: "Size",
				colStatus: "Status",
				colCreds: "Creds",
				noId: "(CLI gave no id)",
				secretBadge: "creds",
				secretTip: "This snapshot includes .credentials.yaml (your login credentials). To leave it out, turn off “Include login credentials” below and back up again.",
				reasonManual: "Manual",
				reasonAuto: "Automatic",
				reasonPreRestore: "Pre-restore",
				reasonPreUpgrade: "Pre-upgrade",
				statusOk: "Healthy",
				statusUnknown: "Not verified",
				statusBad: "Possibly corrupt",
				planUnknown: "Changed-file count unknown (the CLI didn't report it)",
				planTotalOne: "Will change {n} file",
				planTotalMany: "Will change {n} files",
				planDetail: " (added {a} · changed {c} · deleted {d})",
				planItem: "{name}: {a} added, {c} changed, {d} deleted",
				previewTitle: "Restore preview (nothing written yet)",
				previewLine: "Snapshot {id} — {count}.",
				previewNote: "On confirm, the current contents are moved to $DSH_HOME/guard/pre-restore-<time>/ (not deleted) first, then the snapshot is written.",
				restoreConfirm: "Restore now",
				cancel: "Cancel",
				create: "Back up now",
				creating: "Backing up…",
				verify: "Verify",
				verifying: "Verifying…",
				delete: "Delete",
				deleting: "Deleting…",
				restore: "Restore",
				previewing: "Previewing…",
				refresh: "Refresh",
				missingTitle: "guard isn't installed",
				missingBody1: "This panel is only a window onto dsh-guard. Without the CLI it can neither read anything nor do anything.",
				missingNext: "Ask whoever maintains this machine to run install.sh from the dsh-guard repo (on Windows, windows\\dsh-guard.ps1), then click Refresh below.",
				missingBody2: "You can also install it yourself: put the dsh-guard executable in ~/.local/bin/dsh-guard, or point DSH_GUARD_BIN at it.",
				errorTitle: "This panel hit an error — the settings page is fine",
				policy1: "Delete only moves a snapshot into trash/ — you can get it back; a restore first saves the current contents into pre-restore-<time>/.",
				policy2: "The last 7 snapshots are kept by default; scheduled backups are installed by install.sh --timer (an unchanged tree is skipped)",
				noteReadFail: "Couldn't read snapshots: {detail}",
				noteParseFail: "The snapshot list could not be parsed: {detail}",
				noteReadNotSent: "The read never went out: {detail}",
				noteActFail: "Couldn't handle the result: {detail}",
				noteActNotSent: "The action never went out: {detail}",
				createDone: "Backup created",
				createDetailOne: " ({files} file, {size})",
				createDetailMany: " ({files} files, {size})",
				colon: ": ",
				createSkipped: "No snapshot this time: {why} (to force one, clear the interval or change DSH_BACKUP_MIN_HOURS)",
				verifyOk: "Verification passed: {id}",
				verifyBad: "Verification failed, or the CLI gave no verdict: {id}",
				deleteConfirm: "Delete snapshot {id}?\n\nIt is only moved into trash/ — not erased — but restores will not use it again.",
				deleteDone: "Moved to trash/: {id}",
				previewSame: "Preview ready — the target already matches this snapshot; no files would change.",
				previewOk: "Preview ready — nothing on disk has changed; confirming is what writes.",
				restoreConfirmAsk: "Really overwrite the current contents with {id}?\n\nThe current contents are moved into the pre-restore folder (not deleted) first, then the snapshot is written.",
				restoreDone: "Restore complete. ",
				restorePre: "The previous contents are in {path} (not deleted). ",
				restoreRestart: "Restart the harness so it reads the new configuration.",
				restoreCancelled: "Cancelled — nothing on disk changed.",
				askReason: "Reason for this backup? (leave it empty for manual)",
				locationPrefix: "Location: ",
				locationLabelShort: "Location",
				locShort: "Click “Reveal folder” to open it; “Change” only affects future backups.",
				secretsShort: "Include .credentials.yaml (login credentials); turning it off applies from the next backup.",
				secretShort: "This snapshot contains .credentials.yaml (login credentials).",
				policyShort: "Delete moves it to trash/ (recoverable); a restore saves pre-restore/<time> first; 7 kept by default.",
				locationHint: "Backups live in this folder — click “Reveal folder” to open it in your file manager. To change it, click “Change”; that only affects future backups, and existing snapshots stay where they are.",
				rootLoading: "Reading…",
				rootUnknown: "unknown",
				reveal: "Reveal folder",
				revealOpened: "Opened in the file manager: {path}",
				revealDone: "Opened in the file manager",
				revealFail: "Couldn't open the folder: {detail}",
				copyPath: "Copy path",
				change: "Change",
				copyOk: "Path copied",
				copySelected: "Copy failed — the path is selected; press Ctrl+C",
				copyFail: "Copy failed — select the path and copy it manually",
				settingLabel: "Backup folder",
				settingPlaceholder: "Absolute path of the backup folder",
				chooseDir: "Choose folder",
				save: "Save",
				saving: "Saving…",
				saveOk: "Backup folder saved: {path}",
				saveFail: "Couldn't save: {detail}",
				saveEmpty: "Enter a folder first",
				configHint: "Only future backups go to the new place; existing snapshots stay where they are — move them over yourself if you want them there.",
				pickFail: "The folder picker failed: {detail}",
				secretsLabel: "Include login credentials",
				secretsHint: "Login credentials (.credentials.yaml) are backed up by default, so you can still sign in right after a restore. Turn this off to keep them out of backups — it applies from the next backup, and existing snapshots are unchanged.",
				secretsToggleTip: "Also put .credentials.yaml (login credentials) into each snapshot.",
				secretsOnNote: "Turned on — applies from the next backup; existing snapshots are unchanged.",
				secretsOffNote: "Turned off — applies from the next backup; existing snapshots are unchanged.",
				noteConfigFail: "Couldn't read the configuration: {detail}",
				configMissing: "The server returned no configuration",
				noNetwork: "The request never left (network or server unreachable)"
			}
		};

		// ── 语言检测 ────────────────────────────────────────────────────────────
		// 第一优先：宿主的 locale 包（模块级或 ctx 服务上的 getLocale()）。
		// 拿不到才退回浏览器语言，最后英文。
		var LOCALE_MODULE = null;
		try {
			var loadedLocaleModule = require("@deepseek-ai/dsh-client-locale");
			if (loadedLocaleModule !== null && (typeof loadedLocaleModule === "object" || typeof loadedLocaleModule === "function")) {
				LOCALE_MODULE = loadedLocaleModule;
			}
		} catch (e) { /* 没装 / 还没到货 → 往下退 */ }

		var LOCALE_SERVICE = null;
		var activeId = "";

		function snapshotId(target) {
			try {
				if (target === null || target === undefined) return "";
				var read = null;
				if (typeof target.getLocale === "function") read = target.getLocale;
				else if (typeof target.getSnapshot === "function") read = target.getSnapshot;
				if (read === null) return "";
				var snapshot = read.call(target);
				if (typeof snapshot === "string") return snapshot;
				if (snapshot !== null && typeof snapshot === "object") {
					var active = str(snapshot.active);
					if (active.length > 0) return active;
					var id = str(snapshot.id);
					if (id.length > 0) return id;
				}
			} catch (e) { /* 读不到就当没有 */ }
			return "";
		}
		function moduleLocaleId() {
			if (LOCALE_MODULE === null) return "";
			var id = snapshotId(LOCALE_MODULE);
			if (id.length > 0) return id;
			id = snapshotId(LOCALE_MODULE.default);
			if (id.length > 0) return id;
			return snapshotId(LOCALE_MODULE.locale);
		}
		function localeService() {
			if (LOCALE_SERVICE !== null) return LOCALE_SERVICE;
			if (PLUGIN_CTX === null) return null;
			try {
				if (typeof PLUGIN_CTX.get === "function") {
					var viaGet = PLUGIN_CTX.get("locale");
					if (viaGet !== null && viaGet !== undefined) { LOCALE_SERVICE = viaGet; return viaGet; }
				}
			} catch (e) { /* 未声明的服务读不到 */ }
			try {
				var direct = PLUGIN_CTX.locale;
				if (direct !== null && direct !== undefined) { LOCALE_SERVICE = direct; return direct; }
			} catch (e2) { /* 同上 */ }
			return null;
		}
		function contextLocaleId() {
			var service = localeService();
			if (service === null) return "";
			return snapshotId(service);
		}
		function browserLocaleId() {
			try {
				var nav = typeof navigator !== "undefined" ? navigator : null;
				if (nav === null || nav === undefined) return "";
				var language = str(nav.language);
				if (language.length > 0) return language;
				var languages = Array.isArray(nav.languages) ? nav.languages : [];
				for (var index = 0; index < languages.length; index++) {
					var one = str(languages[index]);
					if (one.length > 0) return one;
				}
			} catch (e) { /* 没有 navigator */ }
			return "";
		}
		function detectLocaleId() {
			var id = moduleLocaleId();
			if (id.length > 0) return id;
			id = contextLocaleId();
			if (id.length > 0) return id;
			id = browserLocaleId();
			return id.length > 0 ? id : "en";
		}
		function refreshLocale() {
			try {
				var id = detectLocaleId();
				if (id.length > 0) activeId = id;
			} catch (e) { /* 检测失败就继续用上一次的 */ }
		}
		function lang() {
			if (activeId.length === 0) refreshLocale();
			return /^zh/i.test(activeId) ? "zh" : "en";
		}
		function t(key, vars) {
			var language = lang();
			var dict = MESSAGES[language] !== undefined ? MESSAGES[language] : MESSAGES.en;
			var text = dict[key];
			if (typeof text !== "string") text = MESSAGES.en[key];
			if (typeof text !== "string") text = key;
			if (vars === null || vars === undefined) return text;
			for (var name in vars) {
				if (!Object.prototype.hasOwnProperty.call(vars, name)) continue;
				text = text.split("{" + name + "}").join(str(vars[name]));
			}
			return text;
		}
		function plural(n, oneKey, manyKey) {
			var count = num(n);
			var values = { n: String(count === null ? 0 : count) };
			return t(count === 1 ? oneKey : manyKey, values);
		}
		// 宿主语言变了就重画：优先用 locale 服务的 subscribe，模块级有这个能力也接上。
		function subscribeLocale(listener) {
			var service = localeService();
			if (service !== null) {
				try {
					if (typeof service.subscribe === "function") {
						var off = service.subscribe(function () {
							try { refreshLocale(); listener(); } catch (e) { /* 订阅回调不能炸 */ }
						});
						if (typeof off === "function") return off;
					}
				} catch (e) { /* 退到模块级 */ }
			}
			if (LOCALE_MODULE !== null) {
				var seen = [];
				var candidates = [LOCALE_MODULE, LOCALE_MODULE.default, LOCALE_MODULE.locale];
				for (var index = 0; index < candidates.length; index++) {
					var one = candidates[index];
					if (one === null || one === undefined || seen.indexOf(one) >= 0) continue;
					seen.push(one);
					try {
						if (typeof one.subscribe === "function") {
							var undo = one.subscribe(function () {
								try { refreshLocale(); listener(); } catch (e) { /* 同上 */ }
							});
							if (typeof undo === "function") return undo;
						}
					} catch (e2) { /* 试下一个 */ }
				}
			}
			return null;
		}
		function timeLocale() {
			return lang() === "zh" ? "zh-CN" : "en-US";
		}

		// ── 数据整形：CLI 的字段一个都不能假设存在 ───────────────────────────────
		function str(value) {
			if (value === null || value === undefined) return "";
			try { return String(value); } catch (e) { return ""; }
		}
		function num(value) {
			if (typeof value === "number") return Number.isFinite(value) && value >= 0 ? value : null;
			if (typeof value === "string" && value.trim().length > 0) {
				var parsed = Number(value);
				return Number.isFinite(parsed) && parsed >= 0 ? parsed : null;
			}
			return null;
		}
		function asArray(value) {
			return Array.isArray(value) ? value : [];
		}
		function isTrue(value) {
			return value === true || value === 1 || value === "1" || value === "true" || value === "True" || value === "yes";
		}
		function formatTime(value) {
			var text = str(value);
			if (text.length === 0) return "—";
			try {
				var date = new Date(text);
				if (isNaN(date.getTime())) return text;
				return date.toLocaleString(timeLocale(), { hour12: false });
			} catch (e) { return text; }
		}
		function formatBytes(value) {
			var bytes = num(value);
			if (bytes === null) return "—";
			if (bytes < 1024) return bytes + " B";
			var kb = bytes / 1024;
			if (kb < 1024) return kb.toFixed(kb < 10 ? 1 : 0) + " KB";
			var mb = kb / 1024;
			if (mb < 1024) return mb.toFixed(mb < 10 ? 1 : 0) + " MB";
			return (mb / 1024).toFixed(2) + " GB";
		}
		var REASON_KEYS = { manual: "reasonManual", auto: "reasonAuto", "pre-restore": "reasonPreRestore", "pre-upgrade": "reasonPreUpgrade" };
		function reasonLabel(value) {
			var key = str(value);
			if (key.length === 0) return "—";
			if (REASON_KEYS[key] !== undefined) {
				var label = t(REASON_KEYS[key]);
				return lang() === "zh" ? label + "（" + key + "）" : label + " (" + key + ")";
			}
			return key;
		}
		function statusOf(row) {
			var state = str(row.status).toLowerCase();
			if (state === "ok" || state === "good" || state === "healthy") return { text: t("statusOk"), color: OK };
			if (state.length === 0) return { text: t("statusUnknown"), color: DIM };
			return { text: t("statusBad"), color: BAD };
		}
		// dry-run 的真实形状（guard-backup.sh 就是这么回的）：
		// {ok, dryRun, id, items:[{item,added,changed,deleted}], added, changed, deleted}
		// 注意 changed 只是「改动」这一类，不是总数——总数是 added+changed+deleted，
		// 也不能拿 files（快照里的文件总数）冒充改动数。
		// 这里同时兼容 diff:{added,updated,deleted} 这种写法，契约只说「只报 diff」。
		function restorePlan(result) {
			var plan = { total: null, added: null, changed: null, deleted: null, lines: [] };
			if (result === null || typeof result !== "object") return plan;
			var bucket = result.diff !== null && typeof result.diff === "object" ? result.diff : result;
			var added = num(bucket.added !== undefined ? bucket.added : bucket.created);
			var changed = num(bucket.changed !== undefined ? bucket.changed : bucket.updated !== undefined ? bucket.updated : bucket.modified);
			var deleted = num(bucket.deleted !== undefined ? bucket.deleted : bucket.removed);
			if (added !== null || changed !== null || deleted !== null) {
				plan.added = added === null ? 0 : added;
				plan.changed = changed === null ? 0 : changed;
				plan.deleted = deleted === null ? 0 : deleted;
				plan.total = plan.added + plan.changed + plan.deleted;
			}
			var items = Array.isArray(result.items) ? result.items : Array.isArray(result.changes) ? result.changes : Array.isArray(result.plan) ? result.plan : null;
			if (items !== null) {
				var summed = 0;
				var counted = false;
				plan.lines = items.slice(0, 20).map(function (row) {
					var name = row !== null && typeof row === "object" ? str(row.item || row.path || row.file || row.name) : str(row);
					if (row === null || typeof row !== "object") return name;
					var a = num(row.added);
					var c = num(row.changed);
					var d = num(row.deleted);
					if (a === null && c === null && d === null) return name;
					counted = true;
					summed += (a === null ? 0 : a) + (c === null ? 0 : c) + (d === null ? 0 : d);
					return t("planItem", { name: name, a: String(a === null ? 0 : a), c: String(c === null ? 0 : c), d: String(d === null ? 0 : d) });
				}).filter(function (line) { return line.length > 0; });
				if (plan.total === null) plan.total = counted ? summed : items.length;
			}
			if (plan.total === null) {
				// 只剩「CLI 只报了一个总数」的情况：files 是最后的兜底，不是首选。
				var loose = num(result.changedFiles !== undefined ? result.changedFiles : result.diffFiles !== undefined ? result.diffFiles : result.files !== undefined ? result.files : result.count);
				if (loose !== null) plan.total = loose;
			}
			return plan;
		}
		function planText(plan) {
			if (plan === null || plan.total === null) return t("planUnknown");
			var text = t(plan.total === 1 ? "planTotalOne" : "planTotalMany", { n: String(plan.total) });
			if (plan.added !== null && plan.changed !== null && plan.deleted !== null) {
				text += t("planDetail", { a: String(plan.added), c: String(plan.changed), d: String(plan.deleted) });
			}
			return text;
		}
		var SERVER_MISSING = "dsh-guard 未安装";
		function errorText(body, status) {
			var message = body !== null && typeof body === "object" ? str(body.error) : "";
			if (message.length > 0 && message !== SERVER_MISSING) return message;
			if (status === 503 || message === SERVER_MISSING) return t("missingTitle");
			return status === 0 ? t("noNetwork") : "HTTP " + status;
		}

		// fetch 永远回一个对象，永远不 reject —— 面板里没有一个按钮需要写 .catch。
		function request(path, method) {
			if (typeof fetch !== "function") return Promise.resolve({ status: 0, body: null });
			try {
				return fetch(API + path, { method: method || "GET", credentials: "same-origin" })
					.then(function (response) {
						var status = response !== null && typeof response.status === "number" ? response.status : 0;
						var reading = response !== null && typeof response.json === "function"
							? response.json().then(function (body) { return body; }, function () { return null; })
							: Promise.resolve(null);
						return reading.then(function (body) { return { status: status, body: body }; }, function () { return { status: status, body: null }; });
					})
					.catch(function () { return { status: 0, body: null }; });
			} catch (e) {
				return Promise.resolve({ status: 0, body: null });
			}
		}
		function askConfirm(question) {
			try {
				if (typeof window === "undefined" || typeof window.confirm !== "function") return false;
				return window.confirm(question) === true;
			} catch (e) { return false; }
		}
		function askReason() {
			try {
				if (typeof window === "undefined" || typeof window.prompt !== "function") return "manual";
				var answer = window.prompt(t("askReason"), "manual");
				if (answer === null) return null;
				var trimmed = str(answer).trim();
				return trimmed.length === 0 ? "manual" : trimmed.slice(0, 64);
			} catch (e) { return "manual"; }
		}
		function configOf(answer) {
			try {
				if (answer !== null && typeof answer === "object" && answer.body !== null && typeof answer.body === "object") {
					var config = answer.body.config;
					if (config !== null && typeof config === "object") return config;
				}
			} catch (e) { /* 形状不对就当没有 */ }
			return null;
		}
		function uiWorkspace() {
			if (PLUGIN_CTX === null) return null;
			try {
				if (typeof PLUGIN_CTX.get === "function") {
					var viaGet = PLUGIN_CTX.get("uiWorkspace");
					if (viaGet !== null && viaGet !== undefined) return viaGet;
				}
			} catch (e) { /* 没注入 */ }
			try {
				var direct = PLUGIN_CTX.uiWorkspace;
				if (direct !== null && direct !== undefined) return direct;
			} catch (e2) { /* 同上 */ }
			return null;
		}
		function pickAvailable() {
			try {
				var workspace = uiWorkspace();
				return !!(workspace !== null && workspace.directoryPicker !== null && workspace.directoryPicker !== undefined && typeof workspace.directoryPicker.pick === "function");
			} catch (e) { return false; }
		}
		function pickedPath(result) {
			try {
				if (typeof result === "string") return result;
				if (result === null || typeof result !== "object" || result.ok !== true) return "";
				if (typeof result.value === "string") return result.value;
				if (result.value !== null && typeof result.value === "object") return str(result.value.path);
			} catch (e) { /* 形状不对 = 没选 */ }
			return "";
		}

		// ── 视觉 ────────────────────────────────────────────────────────────────
		function button(label, onClick, options) {
			var opts = options || {};
			var disabled = opts.disabled === true;
			var base = opts.primary ? ACCENT : "transparent";
			var style = {
				padding: "6px 12px",
				borderRadius: 8,
				border: "1px solid " + BORDER,
				background: base,
				color: opts.primary ? "#fff" : "inherit",
				cursor: disabled ? "not-allowed" : "pointer",
				opacity: disabled ? 0.45 : 1,
				fontSize: 12,
				transition: "background 120ms ease, filter 120ms ease, transform 60ms ease"
			};
			if (opts.danger) { style.color = BAD; style.borderColor = BAD; }
			// 接触反馈：hover 变底色，按下再深一档并轻微下沉；禁用态一概不响应。
			// 用中性半透明灰，浅色主题是加深、深色主题是变浅。
			function paint(el, state) {
				if (disabled) return;
				if (opts.primary) {
					el.style.filter = state === "active" ? "brightness(0.92)" : state === "hover" ? "brightness(1.12)" : "none";
					el.style.transform = state === "active" ? "translateY(1px)" : "none";
					return;
				}
				el.style.background = state === "active" ? "rgba(127,127,127,0.26)"
					: state === "hover" ? (opts.danger ? "rgba(217,74,74,0.12)" : "rgba(127,127,127,0.16)")
					: base;
				el.style.transform = state === "active" ? "translateY(1px)" : "none";
			}
			return h("button", {
				type: "button",
				key: opts.key || label,
				disabled: disabled,
				onClick: function (event) {
					try { if (!disabled) onClick(event); } catch (e) { /* 按钮不能把面板带下去 */ }
				},
				onMouseEnter: function (event) { try { paint(event.currentTarget, "hover"); } catch (e) { /* 反馈失败不影响点击 */ } },
				onMouseLeave: function (event) { try { paint(event.currentTarget, "idle"); } catch (e) { /* 同上 */ } },
				onMouseDown: function (event) { try { paint(event.currentTarget, "active"); } catch (e) { /* 同上 */ } },
				onMouseUp: function (event) { try { paint(event.currentTarget, "hover"); } catch (e) { /* 同上 */ } },
				style: style
			}, label);
		}
		function noteBar(vm) {
			if (vm.note.text.length === 0) return null;
			var color = vm.note.kind === "error" ? BAD : vm.note.kind === "ok" ? OK : DIM;
			return h("div", { key: "note", style: { fontSize: 12, color: color, marginTop: 8 } }, vm.note.text);
		}
		function missingBlock(vm) {
			return h("div", { style: { border: "1px solid " + BORDER, borderRadius: 10, padding: "16px 18px", background: BG } },
				h("div", { style: { fontWeight: 600, fontSize: 14 } }, t("missingTitle")),
				h("div", { style: { fontSize: 12, color: DIM, marginTop: 8, lineHeight: 1.8 } },
					t("missingBody1"),
					h("br"),
					// 给人能照做的一步，而不是只说「未安装」。
					h("span", { style: { color: TEXT, fontWeight: 600 } }, t("missingNext")),
					h("br"),
					t("missingBody2")),
				h("div", { style: { display: "flex", gap: 8, marginTop: 12 } },
					button(t("refresh"), vm.onReload, { primary: true, key: "missing-refresh" })));
		}
		function previewCard(vm) {
			var preview = vm.preview;
			if (preview === null) return null;
			var plan = preview.plan !== null && typeof preview.plan === "object" ? preview.plan : { total: null, added: null, changed: null, deleted: null, lines: [] };
			var countText = planText(plan);
			var lines = Array.isArray(plan.lines) ? plan.lines : [];
			return h("div", { key: "preview", style: { border: "1px solid " + WARN, borderRadius: 10, padding: "12px 14px", marginTop: 10, background: BG } },
				h("div", { style: { fontWeight: 600, fontSize: 13, color: WARN } }, t("previewTitle")),
				h("div", { style: { fontSize: 12, marginTop: 6, lineHeight: 1.8 } },
					t("previewLine", { id: preview.id, count: countText }),
					h("br"),
					t("previewNote")),
				lines.length > 0 ? h("div", { style: { fontSize: 11, color: DIM, marginTop: 6, fontFamily: MONO, lineHeight: 1.7 } },
					lines.map(function (line, index) { return h("div", { key: "plan-" + index }, line); })) : null,
				h("div", { style: { display: "flex", gap: 8, marginTop: 10 } },
					button(t("restoreConfirm"), vm.onRestoreYes, { primary: true, disabled: vm.busy.length > 0, key: "restore-yes" }),
					button(t("cancel"), vm.onRestoreCancel, { key: "restore-cancel" })));
		}
		function secretsBadge() {
			return h(Tip, { key: "creds", text: t("secretShort") },
				h("span", {
				style: {
					display: "inline-block",
					fontSize: 10,
					lineHeight: "16px",
					padding: "0 6px",
					borderRadius: 6,
					color: WARN,
					border: "1px solid " + WARN,
					background: "rgba(179,107,0,0.08)",
					cursor: "help",
					whiteSpace: "nowrap"
				}
			}, t("secretBadge")));
		}
		function rowsView(vm) {
			if (vm.loading) return h("div", { style: { fontSize: 12, color: DIM, padding: "14px 2px" } }, t("loadingSnapshots"));
			if (vm.snapshots.length === 0) {
				return h("div", { style: { fontSize: 12, color: DIM, padding: "14px 2px" } }, t("emptySnapshots"));
			}
			var header = h("div", { key: "head", style: { display: "grid", gridTemplateColumns: GRID, gap: 8, fontSize: 11, color: DIM, padding: "6px 10px", borderBottom: "1px solid " + BORDER, background: "var(--dsw-alias-bg-layer-2, rgba(127,127,127,0.06))" } },
				h("div", null, t("colTime")),
				h("div", null, t("colReason")),
				h("div", { style: { textAlign: "center" } }, t("colSize")),
				h("div", { style: { textAlign: "center" } }, t("colStatus")),
				h("div", { style: { textAlign: "center" } }, t("colCreds")));
			var rows = vm.snapshots.map(function (row, index) {
				var id = str(row.id);
				var selected = id.length > 0 && id === vm.selected;
				var status = statusOf(row);
				var secrets = row.containsSecrets === true;
				return h("div", {
					key: "row-" + (id.length > 0 ? id : String(index)),
					onClick: function () { try { vm.onSelect(id); } catch (e) { /* 点选失败不算事 */ } },
					// 行也要有接触反馈：没选中时悬停给一层淡灰，选中后保持高亮。
					onMouseEnter: function (event) { try { if (!selected) event.currentTarget.style.background = "rgba(127,127,127,0.14)"; } catch (e) {} },
					onMouseLeave: function (event) { try { if (!selected) event.currentTarget.style.background = "transparent"; } catch (e) {} },
					style: {
						display: "grid",
						gridTemplateColumns: GRID,
						gap: 8,
						fontSize: 12,
						padding: "8px",
						cursor: "pointer",
						background: selected ? "var(--dsw-alias-bg-layer-2, rgba(74,125,255,0.10))" : "transparent",
						borderBottom: "1px solid " + BORDER,
						alignItems: "baseline"
					}
				},
					// 时间 + id 两行：id 才是删除/恢复的把手，只给时间等于让人盲选。
					h("div", null,
						h("div", { style: { fontFamily: MONO, fontSize: 11 } }, formatTime(row.createdAt || row.at || row.time)),
						h("div", { style: { fontFamily: MONO, fontSize: 10, color: DIM } }, id.length > 0 ? id : t("noId"))),
					h("div", null, reasonLabel(row.reason)),
					h("div", { style: { fontSize: 11, textAlign: "center" } }, formatBytes(row.bytes !== undefined ? row.bytes : row.size)),
					h("div", { style: { color: status.color, textAlign: "center" } }, status.text),
					h("div", { style: { textAlign: "center" } }, secrets ? secretsBadge() : h("span", { style: { color: DIM } }, "—")));
			});
			return h("div", { key: "table", style: { border: "1px solid " + BORDER, borderRadius: 10, overflow: "hidden" } }, [header].concat(rows));
		}
		// 界面上只留按钮和必要的标签；解释、路径这些「小字」统统进 title。
		// 用户没那么耐心读一段灰字，hover 一下反而是最省事的入口。
		// 悬停/聚焦立刻出气泡，并给目标一个中性半透明底色：
		// 白底上它让区域变深，黑底上变浅 —— 一个值同时满足两套主题。
		//
		// 刻意不用 useState：这个面板的测试用的是一个按调用序号发状态的 React 桩，
		// 多一个 hook 就会让后面的组件拿到错的状态。气泡直接挂到 body 上，零 hook。
		// 小窗就该用小字：字号 10→9、行高 1.5→1.4、内边距 6/8→5/7、最大宽 240→220。
		// 注意：这里是用 node.style[key] = value 直接赋值的，**数字必须带单位**，
		// 否则浏览器会当非法值丢掉（fontSize: 10 被忽略 → 实际按 16px 渲染，
		// 这就是上一版"小窗里字还这么大"的原因）。
		var TIP_STYLE = {
			position: "fixed", zIndex: "2147483000", padding: "5px 7px", borderRadius: "6px",
			fontSize: "9px", lineHeight: "1.4", whiteSpace: "pre-wrap",
			background: "rgba(28,28,30,0.96)", color: "#f2f2f2",
			border: "1px solid rgba(255,255,255,0.12)",
			boxShadow: "0 6px 18px rgba(0,0,0,0.30)", pointerEvents: "none",
			maxWidth: "220px"
		};
		function Tip(props) {
			var text = str(props.text);
			function show(event) {
				try {
					var el = event.currentTarget;
					el.style.background = "rgba(127,127,127,0.18)";
					var r = el.getBoundingClientRect();
					// 全局只留一个气泡：两个 tooltip 挨在一起时，先清掉旧的气泡，
					// 否则上层盖住下层、下层还关不掉（用户实际踩到过）。
					var stale = document.querySelectorAll("[data-tip-bubble]");
					for (var i = 0; i < stale.length; i += 1) {
						if (stale[i].parentNode) stale[i].parentNode.removeChild(stale[i]);
					}
					var node = document.createElement("div");
					node.setAttribute("data-tip-bubble", "1");
					node.textContent = text;
					var width = Math.min(220, Math.max(150, (window.innerWidth || 800) - 32));
					var left = Math.max(8, Math.min(r.left, (window.innerWidth || 800) - width - 8));
					var top = r.bottom + 6;
					if (top + 72 > (window.innerHeight || 600)) top = Math.max(8, r.top - 64);
					for (var key in TIP_STYLE) node.style[key] = TIP_STYLE[key];
					node.style.left = left + "px";
					node.style.top = top + "px";
					node.style.width = width + "px";
					document.body.appendChild(node);
					el.__tip = node;
				} catch (e) { /* 画不出气泡不影响使用 */ }
			}
			function hide(event) {
				try {
					var el = event.currentTarget;
					el.style.background = "transparent";
					var node = el.__tip;
					if (node !== null && node !== undefined && node.parentNode) node.parentNode.removeChild(node);
					el.__tip = null;
				} catch (e) { /* 同上 */ }
			}
			return h("span", {
				"data-tip": text,
				"aria-label": text,
				tabIndex: 0,
				onMouseEnter: show,
				onMouseLeave: hide,
				onFocus: show,
				onBlur: hide,
				style: {
					position: "relative", display: "inline-flex", alignItems: "center",
					borderRadius: 6, padding: "2px 4px", margin: "-2px -4px",
					background: "transparent", transition: "background 120ms",
					cursor: "help", outline: "none"
				}
			}, props.children);
		}

		function infoIcon(title) {
			return h(Tip, { key: "i", text: title },
				h("span", {
					style: {
						display: "inline-flex", alignItems: "center", justifyContent: "center",
						width: 15, height: 15, borderRadius: 8, border: "1px solid " + BORDER,
						fontSize: 10, lineHeight: 1, color: DIM, flex: "0 0 auto"
					}
				}, "i"));
		}

		function locationBlock(vm) {
			var config = vm.config;
			var hasConfig = config !== null && config !== undefined;
			var root = hasConfig ? str(config.backupRoot) : "";
			var pathText = root.length > 0 ? root : (vm.configLoading ? t("rootLoading") : t("rootUnknown"));
			var configError = str(vm.configErr);
			var busy = vm.busy.length > 0;
			var secretsOn = hasConfig && isTrue(config.includeSecrets);
			// 改位置的入口收在「更改」后面：平时只看见路径和两个动作，点开才出现输入框。
			var editor = vm.editorOpen ? [
				h("div", { key: "loc-setting-label", title: t("configHint"), style: { fontSize: 11, color: DIM, marginTop: 12 } }, t("settingLabel")),
				h("div", { key: "loc-setting", style: { display: "flex", gap: 8, flexWrap: "wrap", alignItems: "center", marginTop: 4 } }, [
					h("input", {
						key: "root",
						type: "text",
						value: vm.rootDraft,
						placeholder: t("settingPlaceholder"),
						spellCheck: false,
						disabled: busy,
						onChange: function (event) {
							try {
								var next = event !== null && event !== undefined && event.target !== null && event.target !== undefined ? str(event.target.value) : "";
								vm.onRootDraft(next);
							} catch (e) { /* 输入不能炸面板 */ }
						},
						style: { flex: "1 1 260px", minWidth: 0, padding: "6px 8px", fontSize: 12, fontFamily: MONO, borderRadius: 8, border: "1px solid " + BORDER, background: "transparent", color: "inherit" }
					}),
					vm.canPick ? button(t("chooseDir"), vm.onPickDir, { disabled: busy, key: "pick-dir" }) : null,
					button(vm.busy === "config" ? t("saving") : t("save"), vm.onSaveRoot, { primary: true, disabled: busy, key: "save-root" })
				]),
			] : [];
			var children = [
				h("div", { key: "loc-row", style: { display: "flex", gap: 10, flexWrap: "wrap", alignItems: "flex-start" } }, [
					// 只留「位置 ⓘ」：完整路径在 tooltip 里，复制/打开各有按钮。
					h("div", { key: "loc-path", style: { flex: "1 1 300px", minWidth: 0, display: "flex", gap: 6, alignItems: "center", flexWrap: "wrap" } }, [
						h("span", { key: "loc-label", style: { fontSize: 12, color: DIM, flex: "0 0 auto" } }, t("locationLabelShort")),
						infoIcon(pathText + "\n" + t("locShort")),
						// 视觉隐藏但仍在 DOM 里：剪贴板不可用时靠它选中路径。
						h("span", { key: "loc-value", id: ROOT_ID, style: { position: "absolute", width: 1, height: 1, overflow: "hidden", clip: "rect(0 0 0 0)", whiteSpace: "nowrap" } }, pathText)
					]),
					h("div", { key: "loc-actions", style: { display: "flex", gap: 8 } }, [
						button(t("reveal"), vm.onReveal, { disabled: !hasConfig || busy, key: "reveal" }),
						button(t("copyPath"), vm.onCopy, { disabled: !hasConfig, key: "copy" }),
						button(t("change"), vm.onToggleEditor, { disabled: busy, key: "change" })
					])
				]),
			].concat(editor).concat([
				h(Tip, { key: "secrets", text: t("secretsShort") },
				h("label", { style: { display: "flex", alignItems: "center", gap: 8, marginTop: 10, fontSize: 12, cursor: hasConfig && !busy ? "pointer" : "default" } }, [
					h("input", { key: "secrets-box", type: "checkbox", checked: secretsOn, disabled: !hasConfig || busy, onChange: vm.onToggleSecrets, style: { margin: 0 } }),
					h("span", { key: "secrets-label" }, t("secretsLabel"))
				])),
				configError.length > 0 ? h("div", { key: "loc-error", style: { fontSize: 12, color: BAD, marginTop: 8 } }, configError) : null
			]);
			return h("div", { key: "location", style: { border: "1px solid " + BORDER, borderRadius: 10, padding: "12px 14px", marginTop: 12, background: BG } }, children.filter(Boolean));
		}
		function errorBlock(error) {
			return h("div", { style: { border: "1px solid " + BAD, borderRadius: 10, padding: "12px 14px", fontSize: 12, color: TEXT, background: BG } },
				h("div", { style: { fontWeight: 600, color: BAD } }, t("errorTitle")),
				h("div", { style: { fontSize: 11, color: DIM, marginTop: 6, fontFamily: MONO, lineHeight: 1.7, whiteSpace: "pre-wrap" } }, str(error && (error.stack || error.message)) || str(error)));
		}

		// 纯渲染：不碰 hook、不碰状态，所有输入都是 vm。抛错由调用方兜。
		function renderPanel(vm) {
			refreshLocale();
			if (vm.cliMissing) {
				return h("div", { style: { maxWidth: 720, color: TEXT } }, [missingBlock(vm)].concat([noteBar(vm)].filter(Boolean)));
			}
			var busy = vm.busy.length > 0;
			var hasSelection = vm.selected.length > 0;
			var toolbar = h("div", { key: "toolbar", style: { display: "flex", gap: 8, flexWrap: "wrap", marginTop: 12 } }, [
				button(vm.busy === "create" ? t("creating") : t("create"), vm.onCreate, { primary: true, disabled: busy, key: "create" }),
				button(vm.busy === "verify" ? t("verifying") : t("verify"), vm.onVerify, { disabled: busy || !hasSelection, key: "verify" }),
				button(vm.busy === "delete" ? t("deleting") : t("delete"), vm.onDelete, { disabled: busy || !hasSelection, danger: true, key: "delete" }),
				button(vm.busy === "restore" ? t("previewing") : t("restore"), vm.onRestoreDry, { disabled: busy || !hasSelection, key: "restore" }),
				button(t("refresh"), vm.onReload, { disabled: busy, key: "reload" })
			]);
			var children = [
				h("div", { key: "head", style: { display: "flex", alignItems: "baseline", gap: 8, flexWrap: "wrap" } },
					h("div", { style: { fontSize: 15, fontWeight: 600 } }, t("title")),
					h("div", {
						style: {
							fontSize: 10, lineHeight: "16px", padding: "0 6px", borderRadius: 6,
							color: vm.cliState === "ok" ? OK : WARN,
							border: "1px solid " + (vm.cliState === "ok" ? OK : WARN)
						}
					}, vm.cliState === "ok" ? t("cliOk") : t("cliListDown"))),
				h("div", { key: "meta", style: { display: "flex", alignItems: "center", gap: 6, marginTop: 4 } },
					h("span", { style: { fontSize: 11, color: DIM } },
						plural(vm.snapshots.length, "snapshotsOne", "snapshotsMany") + " · " + (hasSelection ? t("selected", { id: vm.selected }) : t("selectHint"))),
					// 保留/删除/恢复的规矩收进一个 ⓘ，不再占版面。
					infoIcon(t("policyShort"))),
				toolbar,
				noteBar(vm),
				locationBlock(vm),
				previewCard(vm),
				h("div", { style: { marginTop: 12 } }, rowsView(vm)),
			];
			return h("div", { style: { maxWidth: 720, color: TEXT, lineHeight: 1.6 } }, children.filter(Boolean));
		}

		// ── 组件：hook 全部无条件调用，渲染体整块 try/catch ─────────────────────
		function SnapshotsPanel() {
			var snapshotsState = React.useState([]);
			var snapshots = asArray(snapshotsState[0]);
			var setSnapshots = snapshotsState[1];
			var loadingState = React.useState(true);
			var loading = loadingState[0] === true;
			var setLoading = loadingState[1];
			var missingState = React.useState(false);
			var cliMissing = missingState[0] === true;
			var setCliMissing = missingState[1];
			var cliStateState = React.useState("");
			var cliState = str(cliStateState[0]);
			var setCliState = cliStateState[1];
			var noteState = React.useState({ text: "", kind: "info" });
			var note = noteState[0] !== null && typeof noteState[0] === "object" ? noteState[0] : { text: "", kind: "info" };
			var setNote = noteState[1];
			var busyState = React.useState("");
			var busy = str(busyState[0]);
			var setBusy = busyState[1];
			var selectedState = React.useState("");
			var selected = str(selectedState[0]);
			var setSelected = selectedState[1];
			var previewState = React.useState(null);
			var preview = previewState[0] !== null && typeof previewState[0] === "object" ? previewState[0] : null;
			var setPreview = previewState[1];
			// 设置区（存储位置 / 凭据开关）的状态。放在后面，前面的 hook 顺序不变。
			var configState = React.useState(null);
			var config = configState[0] !== null && typeof configState[0] === "object" ? configState[0] : null;
			var setConfig = configState[1];
			var configErrState = React.useState("");
			var configErr = str(configErrState[0]);
			var setConfigErr = configErrState[1];
			var configLoadingState = React.useState(false);
			var configLoading = configLoadingState[0] === true;
			var setConfigLoading = configLoadingState[1];
			var rootDraftState = React.useState("");
			var rootDraft = str(rootDraftState[0]);
			var setRootDraft = rootDraftState[1];
			var draftTouchedState = React.useState(false);
			var draftTouched = draftTouchedState[0] === true;
			var setDraftTouched = draftTouchedState[1];
			var editorOpenState = React.useState(false);
			var editorOpen = editorOpenState[0] === true;
			var setEditorOpen = editorOpenState[1];
			// 语言切换时宿主会调订阅回调，这里只负责把组件重画一次。
			var setLocaleTick = React.useState(0)[1];

			function say(kind, text) {
				try { setNote({ text: str(text), kind: kind }); } catch (e) { /* 状态写不进去也不能炸 */ }
			}
			function adoptConfig(next, forceDraft) {
				try {
					if (next === null || typeof next !== "object") return;
					setConfig(next);
					setConfigErr("");
					if (forceDraft === true || !draftTouched) setRootDraft(str(next.backupRoot));
				} catch (e) { /* 配置形状不对不该把面板带下去 */ }
			}
			function reload() {
				try {
					setLoading(true);
					request("/snapshots", "GET").then(function (answer) {
						try {
							if (answer.status === 200 && answer.body !== null && typeof answer.body === "object" && Array.isArray(answer.body.snapshots)) {
								setSnapshots(answer.body.snapshots);
								setCliMissing(false);
								setCliState("ok");
								setLoading(false);
								if (answer.body.snapshots.length === 0) say("info", "");
								return;
							}
							if (answer.status === 503) {
								setCliMissing(true);
								setCliState("missing");
								setLoading(false);
								return;
							}
							setLoading(false);
							setCliState("error");
							say("error", t("noteReadFail", { detail: errorText(answer.body, answer.status) }));
						} catch (e) { say("error", t("noteParseFail", { detail: str(e && e.message) })); }
					}).catch(function (e) { setLoading(false); say("error", t("noteReadFail", { detail: str(e && e.message) })); });
				} catch (e) { say("error", t("noteReadNotSent", { detail: str(e && e.message) })); }
			}
			function loadConfig() {
				try {
					setConfigLoading(true);
					request("/config", "GET").then(function (answer) {
						try {
							setConfigLoading(false);
							if (answer.status === 200 && answer.body !== null && typeof answer.body === "object" && answer.body.ok === true) {
								var next = configOf(answer);
								if (next !== null) { adoptConfig(next, false); return; }
								setConfigErr(t("configMissing"));
								say("error", t("noteConfigFail", { detail: t("configMissing") }));
								return;
							}
							if (answer.status === 503) { setCliMissing(true); setCliState("missing"); return; }
							var detail = errorText(answer.body, answer.status);
							setConfigErr(detail);
							say("error", t("noteConfigFail", { detail: detail }));
						} catch (e) { setConfigLoading(false); setConfigErr(str(e && e.message)); }
					}).catch(function (e) { setConfigLoading(false); setConfigErr(str(e && e.message)); });
				} catch (e) { setConfigLoading(false); setConfigErr(str(e && e.message)); }
			}
			function bootstrap() {
				reload();
				loadConfig();
			}
			function act(name, path, method, done) {
				try {
					setBusy(name);
					request(path, method).then(function (answer) {
						try {
							setBusy("");
							if (answer.status === 200 && answer.body !== null && typeof answer.body === "object" && answer.body.ok === true) {
								done(answer.body.result);
								return;
							}
							if (answer.status === 503) { setCliMissing(true); setCliState("missing"); return; }
							say("error", errorText(answer.body, answer.status));
						} catch (e) { say("error", t("noteActFail", { detail: str(e && e.message) })); }
					}).catch(function (e) { setBusy(""); say("error", str(e && e.message)); });
				} catch (e) { setBusy(""); say("error", t("noteActNotSent", { detail: str(e && e.message) })); }
			}
			// 配置类 POST 的共同走法：503 归到「未安装」，其余错误必须说出来。
			function configAction(name, path, onSuccess) {
				try {
					setBusy(name);
					request(path, "POST").then(function (answer) {
						try {
							setBusy("");
							if (answer.status === 200 && answer.body !== null && typeof answer.body === "object" && answer.body.ok === true) {
								onSuccess(answer);
								return;
							}
							if (answer.status === 503) { setCliMissing(true); setCliState("missing"); return; }
							say("error", errorText(answer.body, answer.status));
						} catch (e) { say("error", t("noteActFail", { detail: str(e && e.message) })); }
					}).catch(function (e) { setBusy(""); say("error", str(e && e.message)); });
				} catch (e) { setBusy(""); say("error", t("noteActNotSent", { detail: str(e && e.message) })); }
			}
			function copyFallback(path) {
				try {
					if (typeof document !== "undefined" && typeof window !== "undefined" && typeof window.getSelection === "function" && typeof document.createRange === "function") {
						var node = document.getElementById(ROOT_ID);
						if (node !== null && node !== undefined) {
							var range = document.createRange();
							range.selectNodeContents(node);
							var selection = window.getSelection();
							if (selection !== null && selection !== undefined && typeof selection.removeAllRanges === "function") {
								selection.removeAllRanges();
								selection.addRange(range);
								say("info", t("copySelected"));
								return;
							}
						}
					}
				} catch (e) { /* 选不中就走纯提示 */ }
				say("error", t("copyFail"));
			}
			function copyPath(path) {
				try {
					var clip = typeof navigator !== "undefined" ? navigator.clipboard : null;
					if (clip !== null && clip !== undefined && typeof clip.writeText === "function") {
						var writing = clip.writeText(path);
						if (writing !== null && writing !== undefined && typeof writing.then === "function") {
							writing.then(function () { say("ok", t("copyOk")); }, function () { copyFallback(path); });
						} else {
							say("ok", t("copyOk"));
						}
						return;
					}
				} catch (e) { /* 退化成选中文本 */ }
				copyFallback(path);
			}

			var vm = {
				loading: loading,
				cliMissing: cliMissing,
				cliState: cliState,
				snapshots: snapshots,
				selected: selected,
				busy: busy,
				note: note,
				preview: preview,
				config: config,
				configErr: configErr,
				configLoading: configLoading,
				rootDraft: rootDraft,
				editorOpen: editorOpen,
				canPick: pickAvailable(),
				onSelect: function (id) { setSelected(id); setPreview(null); },
				onReload: function () { bootstrap(); },
				onRootDraft: function (value) { setRootDraft(str(value)); setDraftTouched(true); },
				onToggleEditor: function () { setEditorOpen(!editorOpen); },
				onCreate: function () {
					var reason = askReason();
					if (reason === null) return;
					act("create", "/create?reason=" + encodeURIComponent(reason), "POST", function (result) {
						var id = result !== null && typeof result === "object" ? str(result.id) : "";
						var files = result !== null && typeof result === "object" ? num(result.files) : null;
						var bytes = result !== null && typeof result === "object" ? num(result.bytes) : null;
						var detail = files !== null && bytes !== null ? t(files === 1 ? "createDetailOne" : "createDetailMany", { files: String(files), size: formatBytes(bytes) }) : "";
						// create 可能被 CLI 跳过（treeSha256 没变 / 距上次太近），它会把原因放在 skipped 里。
						var skipped = result !== null && typeof result === "object" ? str(result.skipped) : "";
						if (skipped.length > 0) say("info", t("createSkipped", { why: skipped }));
						else say("ok", t("createDone") + (id.length > 0 ? t("colon") + id : "") + detail);
						reload();
					});
				},
				onVerify: function () {
					if (selected.length === 0) return;
					act("verify", "/verify?id=" + encodeURIComponent(selected), "POST", function (result) {
						var ok = result !== null && typeof result === "object" && (result.ok === true || result.status === "ok");
						say(ok ? "ok" : "error", ok ? t("verifyOk", { id: selected }) : t("verifyBad", { id: selected }));
						reload();
					});
				},
				onDelete: function () {
					if (selected.length === 0) return;
					if (!askConfirm(t("deleteConfirm", { id: selected }))) return;
					act("delete", "/delete?id=" + encodeURIComponent(selected), "POST", function () {
						say("ok", t("deleteDone", { id: selected }));
						setSelected("");
						reload();
					});
				},
				onRestoreDry: function () {
					if (selected.length === 0) return;
					act("restore", "/restore?id=" + encodeURIComponent(selected) + "&dryRun=1", "POST", function (result) {
						var plan = restorePlan(result);
						setPreview({ id: selected, plan: plan, result: result });
						// 0 个改动也要说清楚：这时候恢复等于是空操作，不该骗人点确认。
						say("info", plan.total === 0 ? t("previewSame") : t("previewOk"));
					});
				},
				onRestoreYes: function () {
					var target = preview !== null ? str(preview.id) : "";
					if (target.length === 0) return;
					if (!askConfirm(t("restoreConfirmAsk", { id: target }))) return;
					act("restore", "/restore?id=" + encodeURIComponent(target) + "&yes=1", "POST", function (result) {
						setPreview(null);
						var pre = result !== null && typeof result === "object" ? str(result.preRestore) : "";
						say("ok", t("restoreDone") + (pre.length > 0 ? t("restorePre", { path: pre }) : "") + t("restoreRestart"));
						reload();
					});
				},
				onRestoreCancel: function () { setPreview(null); say("info", t("restoreCancelled")); },
				onReveal: function () {
					configAction("reveal", "/reveal", function (answer) {
						var opened = answer.body !== null && typeof answer.body === "object" ? str(answer.body.opened) : "";
						say("ok", opened.length > 0 ? t("revealOpened", { path: opened }) : t("revealDone"));
					});
				},
				onCopy: function () {
					var path = config !== null ? str(config.backupRoot) : "";
					if (path.length === 0) return;
					copyPath(path);
				},
				onSaveRoot: function () {
					var value = str(rootDraft).trim();
					if (value.length === 0) { say("error", t("saveEmpty")); return; }
					configAction("config", "/config?backupRoot=" + encodeURIComponent(value), function (answer) {
						var next = configOf(answer);
						setEditorOpen(false);
						if (next !== null) {
							adoptConfig(next, true);
							setDraftTouched(false);
							say("ok", t("saveOk", { path: str(next.backupRoot) }));
						} else {
							setDraftTouched(false);
							loadConfig();
							say("ok", t("saveOk", { path: value }));
						}
					});
				},
				onPickDir: function () {
					try {
						var workspace = uiWorkspace();
						if (workspace === null || workspace.directoryPicker === null || workspace.directoryPicker === undefined || typeof workspace.directoryPicker.pick !== "function") return;
						var picking = workspace.directoryPicker.pick();
						if (picking !== null && picking !== undefined && typeof picking.then === "function") {
							picking.then(function (result) {
								var path = pickedPath(result);
								if (path.length === 0) return;
								setRootDraft(path);
								setDraftTouched(true);
							}, function (error) {
								say("error", t("pickFail", { detail: str(error && error.message) || str(error) }));
							});
							return;
						}
						var path = pickedPath(picking);
						if (path.length > 0) { setRootDraft(path); setDraftTouched(true); }
					} catch (e) { say("error", t("pickFail", { detail: str(e && e.message) })); }
				},
				onToggleSecrets: function () {
					var next = !(config !== null && isTrue(config.includeSecrets));
					configAction("secrets", "/config?includeSecrets=" + (next ? "1" : "0"), function (answer) {
						var updated = configOf(answer);
						if (updated !== null) adoptConfig(updated, false);
						else loadConfig();
						say("ok", next ? t("secretsOnNote") : t("secretsOffNote"));
					});
				}
			};

			React.useEffect(function () {
				try { bootstrap(); } catch (e) { /* useEffect 里的异常会打穿整页，必须拦住 */ }
				var unsubscribe = null;
				try {
					unsubscribe = subscribeLocale(function () {
						try { setLocaleTick(function (value) { return (num(value) === null ? 0 : value) + 1; }); } catch (e) { /* 重画失败不影响 */ }
					});
				} catch (e2) { unsubscribe = null; }
				return function () {
					try { if (typeof unsubscribe === "function") unsubscribe(); } catch (e3) { /* 退订失败不算事 */ }
				};
			}, []);

			try {
				return renderPanel(vm);
			} catch (error) {
				return errorBlock(error);
			}
		}

		function ErrorBox(props) {
			return errorBlock(props !== null && typeof props === "object" ? props.error : null);
		}

		// 边界组件：子组件渲染期抛错会到这里，而不是白屏整页设置。
		var SoftPanel = null;
		try {
			SoftPanel = class extends React.Component {
				constructor(props) {
					super(props);
					this.state = { error: null };
				}
				static getDerivedStateFromError(error) {
					return { error: error };
				}
				componentDidCatch(error) {
					try { if (typeof console !== "undefined") console.warn("dsh-guard-panel: panel render failed", error); } catch (e) { /* 无 console */ }
				}
				render() {
					try {
						if (this.state !== null && this.state !== undefined && this.state.error !== null) return h(ErrorBox, { error: this.state.error });
						return h(SnapshotsPanel, this.props);
					} catch (error) {
						return h(ErrorBox, { error: error });
					}
				}
			};
		} catch (error) {
			SoftPanel = null;
		}
		if (SoftPanel === null || typeof SoftPanel !== "function") {
			SoftPanel = function (props) {
				try { return h(SnapshotsPanel, props); } catch (error) { return h(ErrorBox, { error: error }); }
			};
		}

		function apply(ctx) {
			try {
				PLUGIN_CTX = ctx;
				function register() {
					return ctx.slots.register({
						name: "settings.section",
						id: "dsh-guard-panel",
						order: 620,
						label: function () {
							try { refreshLocale(); return t("title"); } catch (error) { return "guard · Backups"; }
						}
					}, SoftPanel);
				}
				try {
					ctx.slots.inject("settings.section", register);
				} catch (error) {
					// 没有 slots.inject 的宿主上直接注册；两条路都失败就只是没有面板。
					register();
				}
			} catch (error) {
				try { if (typeof console !== "undefined") console.warn("dsh-guard-panel: section not registered", error); } catch (e) { /* 无 console */ }
			}
		}

		exports.apply = apply;
		exports.inject = inject;
		// 给测试用的入口：真实的组件函数、文案字典、以及当前语言下的标题。
		exports.SnapshotsPanel = SnapshotsPanel;
		exports.SoftPanel = SoftPanel;
		exports.MESSAGES = MESSAGES;
		Object.defineProperty(exports, "TITLE", {
			enumerable: true,
			configurable: true,
			get: function () {
				try { refreshLocale(); return t("title"); } catch (error) { return "guard · Backups"; }
			}
		});
		return module.exports;
	}
});
