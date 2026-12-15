--!strict
-- Tern lens for pr-peek.
--
-- pr-peek prints JSON when PR_PEEK_JSON=1 (see --json in src/main.rs). The
-- `spawn` hook below sets that variable in every new shell pane, and the lens
-- decodes the JSON and renders it with Tern's native table/badge widgets. If
-- the output is not JSON (older pr-peek, an error, PR_PEEK_JSON overridden)
-- the lens returns nil and Tern keeps the raw text.

local ui = tern.ui
local json = tern.json

-- Guard against runaway output; past this we give up and show raw text.
local MAX_LINES = 20000
local MAX_BYTES = 4 * 1024 * 1024

-- How long a PR can go without activity before its title is dimmed; matches
-- STALE_AFTER in src/output.rs.
local STALE_AFTER = 14 * 24 * 3600

type Entry = { position: number?, state: string? }
type Pr = {
	number: number,
	title: string,
	url: string,
	isDraft: boolean?,
	author: string?,
	headRefName: string,
	baseRefName: string,
	reviewDecision: string?,
	checkStatus: string?,
	mergeQueueEntry: Entry?,
	-- pr-peek before 0.6.0 omits these three.
	mergeable: string?,
	createdAt: string?,
	updatedAt: string?,
}
-- role is "author" or "reviewRequested"; older pr-peek omits it (author).
-- attention is true when pullRequests holds only the blocked PRs (--attention).
type Output = {
	owner: string,
	repo: string,
	user: string,
	role: string?,
	attention: boolean?,
	pullRequests: { Pr },
}

type State = {
	run: LensRun,
	lines: { string },
	bytes: number,
	overflow: boolean,
	status: number?,
	warned: boolean,
}

-- Decoding -------------------------------------------------------------------

local function decode(state: State): Output?
	if state.overflow or #state.lines == 0 then
		return nil
	end
	local text = table.concat(state.lines, "\n")
	-- Cheap pre-check so we don't throw on every plain-text run.
	if string.match(text, "^%s*{") == nil then
		return nil
	end
	local ok, value = pcall(json.decode, text)
	if not ok or type(value) ~= "table" or type(value.pullRequests) ~= "table" then
		return nil
	end
	return value :: Output
end

-- Time -----------------------------------------------------------------------

-- Seconds since the epoch of an RFC 3339 time (`2026-09-30T14:03:11Z`, an
-- optional fraction, `Z` or `±hh:mm`), by the days-from-civil algorithm:
-- `os.time` with a table reads local time.
local function epoch(iso: string?): number?
	if iso == nil then
		return nil
	end
	local y, m, d, hh, mm, ss = string.match(iso, "^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
	if not (y and m and d and hh and mm and ss) then
		return nil
	end
	local year, month, day = tonumber(y) :: number, tonumber(m) :: number, tonumber(d) :: number
	if month <= 2 then
		year -= 1
	end
	local era = year // 400
	local yoe = year - era * 400
	local doy = (153 * (if month > 2 then month - 3 else month + 9) + 2) // 5 + day - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	local secs = (era * 146097 + doe - 719468) * 86400
		+ (tonumber(hh) :: number) * 3600
		+ (tonumber(mm) :: number) * 60
		+ (tonumber(ss) :: number)
	local sign, oh, om = string.match(iso, "([+-])(%d%d):(%d%d)$")
	if sign then
		local offset = (tonumber(oh) :: number) * 3600 + (tonumber(om) :: number) * 60
		secs -= if sign == "+" then offset else -offset
	end
	return secs
end

-- A compact duration: "12m", "3h", "12d", "5w", "2y"; matches humanize_age
-- in src/output.rs.
local function humanizeAge(secs: number): string
	local MINUTE, HOUR, DAY = 60, 3600, 86400
	if secs < HOUR then
		return `{secs // MINUTE}m`
	elseif secs < DAY then
		return `{secs // HOUR}h`
	elseif secs < 30 * DAY then
		return `{secs // DAY}d`
	elseif secs < 365 * DAY then
		return `{secs // (7 * DAY)}w`
	end
	return `{secs // (365 * DAY)}y`
end

-- Cells ----------------------------------------------------------------------

local REVIEW: { [string]: { t: string, s: string } } = {
	APPROVED = { t = "✓ approved", s = "success strong" },
	CHANGES_REQUESTED = { t = "✗ changes requested", s = "error strong" },
	REVIEW_REQUIRED = { t = "○ review required", s = "warning strong" },
}

local QUEUE_LABEL: { [string]: string } = {
	AWAITING_CHECKS = "awaiting checks",
	LOCKED = "locked",
	MERGEABLE = "mergeable",
	QUEUED = "queued",
	UNMERGEABLE = "unmergeable",
}

local QUEUE_STYLE: { [string]: string } = {
	MERGEABLE = "success strong",
	UNMERGEABLE = "error strong",
}

local CHECKS: { [string]: { t: string, s: string } } = {
	SUCCESS = { t = "✓ passing", s = "success strong" },
	FAILURE = { t = "✗ failing", s = "error strong" },
	ERROR = { t = "✗ failing", s = "error strong" },
	PENDING = { t = "● pending", s = "warning strong" },
	EXPECTED = { t = "● pending", s = "warning strong" },
}

local function blank(): Span
	return ui.span("—", "muted")
end

local function reviewCell(pr: Pr): Cell
	local r = pr.reviewDecision and REVIEW[pr.reviewDecision]
	if r == nil then
		return blank()
	end
	return ui.span(r.t, r.s)
end

local function checksCell(pr: Pr): Cell
	local status = pr.checkStatus
	if status == nil then
		return blank()
	end
	local c = CHECKS[status]
	if c == nil then
		return ui.span("? unknown", "warning strong")
	end
	return ui.span(c.t, c.s)
end

local function queueCell(pr: Pr): Cell
	local e = pr.mergeQueueEntry
	if e == nil or e.state == nil then
		return blank()
	end
	local state = e.state :: string
	local label = QUEUE_LABEL[state] or string.lower((string.gsub(state, "_", " ")))
	local text = if e.position then string.format("#%d %s", e.position, label) else label
	return ui.span(text, QUEUE_STYLE[state] or "warning strong")
end

local function mergeCell(pr: Pr): Cell
	-- Like the CLI's merge column, only what can't merge is called out.
	if pr.mergeable == "CONFLICTING" then
		return ui.span("✗ conflicts", "error strong")
	elseif pr.mergeable == "UNKNOWN" then
		return ui.span("? unknown", "warning strong")
	end
	return blank()
end

local function ageCell(pr: Pr, now: number): Cell
	local created = epoch(pr.createdAt)
	if created == nil then
		return blank()
	end
	return ui.span(humanizeAge(math.max(0, now - created)), "muted")
end

local function branchCell(pr: Pr): Cell
	return {
		ui.span(pr.headRefName, "mono"),
		ui.span(" → ", "muted"),
		ui.span(pr.baseRefName, "mono muted"),
	}
end

-- Titles of PRs with no activity for STALE_AFTER are dimmed, as in the CLI.
local function titleCell(pr: Pr, now: number): Cell
	local updated = epoch(pr.updatedAt)
	local stale = updated ~= nil and now - updated > STALE_AFTER
	if pr.isDraft then
		return { ui.span(pr.title, if stale then "dim" else "muted"), ui.span("  draft", "muted") }
	end
	return ui.span(pr.title, if stale then "dim" else "strong")
end

-- Summary --------------------------------------------------------------------

local function plural(n: number, word: string): string
	return if n == 1 then `{n} {word}` else `{n} {word}s`
end

local function summary(prs: { Pr }, attention: boolean): Node
	local approved, changes, required, draft, queued, failing, conflicts = 0, 0, 0, 0, 0, 0, 0
	for _, pr in prs do
		if pr.reviewDecision == "APPROVED" then
			approved += 1
		elseif pr.reviewDecision == "CHANGES_REQUESTED" then
			changes += 1
		elseif pr.reviewDecision == "REVIEW_REQUIRED" then
			required += 1
		end
		if pr.isDraft then
			draft += 1
		end
		if pr.mergeQueueEntry ~= nil then
			queued += 1
		end
		if pr.checkStatus == "FAILURE" or pr.checkStatus == "ERROR" then
			failing += 1
		end
		if pr.mergeable == "CONFLICTING" then
			conflicts += 1
		end
	end

	local chips = { ui.badge(plural(#prs, if attention then "blocked PR" else "open PR"), "accent") }
	if approved > 0 then
		table.insert(chips, ui.badge(`{approved} approved`, "success"))
	end
	if changes > 0 then
		table.insert(chips, ui.badge(`{changes} changes requested`, "error"))
	end
	if required > 0 then
		table.insert(chips, ui.badge(`{required} review required`, "warning"))
	end
	if failing > 0 then
		table.insert(chips, ui.badge(`{failing} failing checks`, "error"))
	end
	if conflicts > 0 then
		table.insert(chips, ui.badge(`{conflicts} with conflicts`, "error"))
	end
	if queued > 0 then
		table.insert(chips, ui.badge(`{queued} in merge queue`, "info"))
	end
	if draft > 0 then
		table.insert(chips, ui.badge(plural(draft, "draft"), "neutral"))
	end
	return ui.row(chips)
end

-- View -----------------------------------------------------------------------

local function columns(showAuthor: boolean): { Col }
	local cols: { Col } = {
		{ id = "number", head = "#", priority = 10 },
		{ id = "title", head = "Title", priority = 9, grow = 1, truncate = "end" },
	}
	if showAuthor then
		table.insert(cols, { id = "author", head = "Author", priority = 8 })
	end
	table.insert(cols, { id = "age", head = "Age", priority = 6, align = "end" })
	table.insert(cols, { id = "review", head = "Review", priority = 8 })
	table.insert(cols, { id = "checks", head = "Checks", priority = 8 })
	table.insert(cols, { id = "merge", head = "Conflicts", priority = 8 })
	table.insert(cols, { id = "queue", head = "Merge queue", priority = 7 })
	table.insert(cols, { id = "branch", head = "Branch", priority = 6, truncate = "middle" })
	table.insert(cols, { id = "open", head = "", priority = 5 })
	return cols
end

local function render(out: Output): Node
	-- A review listing is about other people's PRs, so name their authors.
	local reviewing = out.role == "reviewRequested"
	-- --attention lists only the blocked PRs; say so, as the CLI does.
	local attention = out.attention == true
	local head: Spans = {
		ui.span(
			(if attention then "Blocked open PRs " else "Open PRs ")
				.. (if reviewing then "awaiting review from " else "from "),
			"muted"
		),
		ui.span(out.user, "strong"),
		ui.span(" in ", "muted"),
		ui.span(`{out.owner}/{out.repo}`, "strong"),
	}

	local prs = out.pullRequests
	if #prs == 0 then
		local empty = if attention then "No blocked open pull requests." else "No open pull requests."
		return ui.card(head, { ui.text(ui.span(empty, "muted")) })
	end

	-- The age and staleness are as of this render, like the CLI's at print
	-- time; os.time() is UTC seconds.
	local now = os.time()
	local rows: { { Cell } } = {}
	for _, pr in prs do
		local row: { Cell } = { ui.link(`#{pr.number}`, pr.url, "strong"), titleCell(pr, now) }
		if reviewing then
			table.insert(row, ui.span(pr.author or "ghost", "mono"))
		end
		table.insert(row, ageCell(pr, now))
		table.insert(row, reviewCell(pr))
		table.insert(row, checksCell(pr))
		table.insert(row, mergeCell(pr))
		table.insert(row, queueCell(pr))
		table.insert(row, branchCell(pr))
		table.insert(row, ui.link("open ↗", pr.url))
		table.insert(rows, row)
	end

	return ui.card(head, { summary(prs, attention), ui.table(columns(reviewing), rows) })
end

-- Lens -----------------------------------------------------------------------

-- open/line/finish only record: Tern replays them on rehydration, so they
-- must stay side-effect free.
tern.lens.define("pr-peek", {
	open = function(run: LensRun, _cx: EffectCx): State
		return { run = run, lines = {}, bytes = 0, overflow = false, status = nil, warned = false }
	end,

	line = function(state: State, l: LensLine)
		if state.overflow then
			return
		end
		state.bytes += #l.text + 1
		if #state.lines >= MAX_LINES or state.bytes > MAX_BYTES then
			state.overflow = true
			state.lines = {}
			return
		end
		table.insert(state.lines, l.text)
	end,

	finish = function(state: State, status: number)
		state.status = status
	end,

	view = function(state: State): Node?
		-- Partial JSON (command still running) fails to decode and falls
		-- through to the raw view; the closing brace arrives with finish.
		local out = decode(state)
		if out == nil then
			return nil
		end
		local ok, node = pcall(render, out)
		if not ok then
			if not state.warned then
				state.warned = true
				tern.log.warn(`pr-peek lens: render failed: {node}`)
			end
			return nil
		end
		return node
	end,
})

-- Hooks ----------------------------------------------------------------------

-- Make pr-peek emit JSON in every shell Tern spawns so the lens has data to
-- render. Shells opened before the plugin loaded won't have it; `--json` or
-- `export PR_PEEK_JSON=1` works there.
tern.on("spawn", function(spec: SpawnSpec): SpawnSpec?
	spec.env.PR_PEEK_JSON = "1"
	return spec
end)
