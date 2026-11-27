---
name: generate-client-sheet
description: Generate the next time-log sheet for a client on the live Time Log app (timelog-alpha.vercel.app). Creates the sheet with the client's naming pattern, adds sprints for the right date ranges using the client's repos and the branches active in that range, generates AI summaries, and carries over settings from the client's previous sheet. Use when the user asks to "generate/create the last/next sheet for <client>", "make <client>'s sheet", or similar.
---

# Generate the next sheet for a client

The app is a React frontend (`https://timelog-alpha.vercel.app`) talking to a Django API at
`https://timelog-3a1z.onrender.com/api`. Everything is done through that API from the user's
signed-in Chrome tab, using the JWT the app keeps in `sessionStorage.time_log_access`.

Code references if behaviour seems to have changed:
- Naming rules: `backend/sheets/serializers.py` (`SheetCreateSerializer.validate`), `frontend/src/lib/sheetNaming.ts`
- Sprint creation + commit fetching: `backend/sheets/services/sprint_create.py`, `backend/sheets/github_token.py`
- Limits (5 repos per sprint, 5 branches per repo): `backend/sheets/serializers.py`, `frontend/src/lib/addSprintSchema.ts`
- Summary prompt: `backend/sheets/llm_summary.py`
- Excel export: `backend/sheets/services/excel_export.py`

## 1. Open the app

1. Load the Claude in Chrome tools in one ToolSearch call (tabs_context_mcp, tabs_create_mcp, navigate, computer, javascript_tool, read_network_requests).
2. Open `https://timelog-alpha.vercel.app/` in a new tab of the MCP group.
3. If it redirects to `/login`, **do not click Sign in yourself** — ask the user to sign in, then continue.
4. If API calls fail with a network error, the API base may have moved: navigate to `/sheets` and read network requests to find the new host.

Use this helper prefix in every `javascript_tool` call:

```js
const B='https://timelog-3a1z.onrender.com/api';
const H={Authorization:'Bearer '+sessionStorage.getItem('time_log_access'),'Content-Type':'application/json'};
const api=(p,o={})=>fetch(B+p,{headers:H,...o,body:o.body&&JSON.stringify(o.body)}).then(async r=>{const t=await r.text();if(!r.ok)throw new Error(r.status+' '+t.slice(0,300));return t?JSON.parse(t):null});
```

The Render API may be cold (first call can take ~30–60s). On a 401, reload the page so the app refreshes the token.
Keep outputs short (avoid dumping full summaries/raw JSON) — the browser tool truncates long results.

## 2. Learn the client's pattern from history

```js
const clients=await api('/clients/');
const sheets=(await api('/sheets/')).filter(s=>(s.client?.id??s.client)===CLIENT_ID).sort((a,b)=>b.id-a.id);
const last=await api('/sheets/'+sheets[0].id+'/');
```

First read `clients.local.md` next to this file if it exists (gitignored: per-client naming, repos, aliases,
download folders). Match the client name loosely. From the last 2–3 sheets collect:
- `client.sheet_naming_pattern` (`month` | `client_date` | `manual`)
- number of sprints per sheet and their length
- repos (`last.repos[].owner/name`; repos actually used are in `sprints[].sprint_repos[].project`)
- `include_previous_hours`
- the last sprint's `range_end` (where the new sheet should continue)

Branches are **not** stored on sprints — pick them in step 4.

Naming conventions:
- `month` → full month name of the covered month, e.g. `October`.
- `client_date` → `{client_slug}_{M}_{D}` where M_D is the **first sprint's start date** (no zero padding), e.g. `acme_11_1`.

When you learn something new about a client (pattern, repos, folder), update `clients.local.md`, not this file.

## 3. Work out the date ranges

- `month`: target month = the month the user names, otherwise the previous calendar month. Sprint 1 = 1st→15th, sprint 2 = 16th→last day of month.
- `client_date` (weekly cadence): start = day after the previous sheet's last `range_end`; split into consecutive ~7-day sprints until yesterday/today (normally 2 sprints). Name from the first sprint's start date.
- `manual`: ask the user for the name; reuse the previous sheet's cadence for ranges.
- Never overlap a range already in an existing sheet; never go past today.

Show the plan (sheet name, ranges, repos, branches) to the user in one compact block and get a go-ahead before creating anything — it writes to their production data. If the user's request already stated everything explicitly, proceed.

## 4. Choose branches (max 5 per repo, max 5 repos)

**Top priority: no commit of the user's work may be missed.** The number of branches doesn't matter —
coverage does. Work gets merged between branches (feature → staging → main, release branches, etc.),
so pick the branches that *contain* the merged work, and prove that every commit on every branch
in the range is covered.

Run, per repo, over the **whole sheet range** (sprints are sub-ranges, so full-range coverage covers them):

```bash
bash .claude/skills/generate-client-sheet/scripts/pick_branches.sh OWNER REPO START END
```

It scans all branches with `gh`, collects every commit SHA in the range, and greedily picks the
branches covering the most uncovered commits (integration/merge branches win naturally) until
`COVERED == TOTAL_COMMITS`. Use exactly the `BRANCH` lines it prints.

- `COVERED` must equal `TOTAL_COMMITS`. Never proceed with missing commits without telling the user.
- `OVER_LIMIT` (more than 5 branches needed): tell the user which commits/branches would be lost and ask how to proceed — don't silently drop work.
- `NO_COMMITS`: drop that repo from the sprint.
- Ties go to integration branches (staging/main/master/develop/release), which hold the merged work.
- Always paginate commit lists (`--paginate`) — a single `per_page=100` page silently undercounts busy branches.
- Commits are deduped by SHA server-side, so overlapping branches are harmless.
- In the plan shown to the user, state "X/X commits covered" per repo.
- If `gh` is unavailable, stop and tell the user — don't fall back to the default branch only.

## 5. Create the sheet and sprints

```js
const sheet=await api('/sheets/',{method:'POST',body:{client_id:CLIENT_ID,name:SHEET_NAME}});
await api('/sheets/'+sheet.id+'/',{method:'PATCH',body:{include_previous_hours:PREV_FLAG}});
const sprint=await api('/sheets/'+sheet.id+'/sprints/',{method:'POST',body:{
  range_start:'YYYY-MM-DD', range_end:'YYYY-MM-DD',
  repos:[{owner:'OWNER',name:'REPO',branches:['staging','feature/x']}]
}});
```

Always pass `name` explicitly — the backend's auto-name uses *today's* date, not the sprint start.
Create sprints oldest first. A 502/401/403 on sprint creation is a GitHub error; a 503 means `GITHUB_TOKEN` isn't set on the server — report it and stop.

## 6. Summaries

For each sprint that has commits:

```js
const msgs=await api('/sprints/'+sprint.id+'/conversation/',{method:'POST',body:{init:true}});
const summary=msgs.find(m=>m.role==='assistant').content;
await api('/sheets/'+sheet.id+'/sprints/'+sprint.id+'/',{method:'PATCH',body:{summary}});
```

(503 = `OPENAI_API_KEY` missing, 502 = OpenAI failed; retry once, then leave summary empty and report.)

## 7. Hours

`time_hours` can't be derived from commits. If the user gave hours, PATCH `{time_hours: N}` per sprint; otherwise leave them empty and ask for them in the final message (offer to fill them in).

New sheets default to `include_previous_hours: true` — always PATCH it to match the previous sheet.

Verify nothing was missed: each sprint's `sprint_repos[].raw_commits_json.length` (from `GET /sheets/<id>/`;
sprints come newest first) must add up to the script's `TOTAL_COMMITS` for that repo. Don't count by splitting
`commit_messages` — commit bodies contain blank lines.

## Download the Excel (when asked)

Target folder: the client's download folder from `clients.local.md`; if none, ask the user and record it there.

The browser tool blocks returning file bytes, so: fetch `GET /sheets/<id>/export/` in the page, then trigger an
`<a download="<sheet name>.xlsx">` click on a blob URL. Chrome may leave it in `%USERPROFILE%\Downloads` as a
`<uuid>.tmp` (pending its download prompt) — check it starts with `PK`, copy it to the target folder as
`<sheet name>.xlsx`, then open it with `start "" "<path>"`. Don't use the app's Export button (native save dialog).

## 8. Report

Finish with: sheet name + link `https://timelog-alpha.vercel.app/sheets/<id>`, each sprint's range, repos/branches used, commit counts, and what's still missing (hours). The user downloads the Excel from that page ("Export"), or open it for them. Close the tab you opened unless the user wants it.
