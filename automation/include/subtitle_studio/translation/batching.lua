-- subtitle_studio.translation.batching
--
-- Batch planning with a bounded context window.
--
-- A translation job never sends the whole document for one line: lines are
-- grouped into batches of `batch_size`, and each batch carries at most
-- `context_lines` neighbouring dialogue lines before and after it. Context
-- lines are marked as context-only by `translation.prompt`; they are never
-- expected back from the provider.
--
-- Planning is pure and deterministic so an interrupted job can be resumed by
-- replanning the same lines and skipping the ids that already have drafts.

local M = {}

local function clamp_int(value, default, min, max)
  local n = tonumber(value)
  if n == nil then
    n = default
  end
  n = math.floor(n)
  if n < min then
    n = min
  end
  if max and n > max then
    n = max
  end
  return n
end

--- Split items into batches with context.
-- @param items array of {id=string, text=string, ...} in document order
-- @param opts table {batch_size=number, context_lines=number}
-- @return array of batches:
--   {index=, items={item,…}, context_before={item,…}, context_after={item,…}}
function M.plan(items, opts)
  opts = opts or {}
  items = items or {}

  local size = clamp_int(opts.batch_size, 25, 1, 100)
  local context = clamp_int(opts.context_lines, 0, 0, 10)
  local total = #items
  local batches = {}

  local first = 1
  while first <= total do
    local last = math.min(first + size - 1, total)
    local batch = {
      index = #batches + 1,
      first = first,
      last = last,
      items = {},
      context_before = {},
      context_after = {},
    }

    for i = first, last do
      batch.items[#batch.items + 1] = items[i]
    end
    for i = math.max(1, first - context), first - 1 do
      batch.context_before[#batch.context_before + 1] = items[i]
    end
    for i = last + 1, math.min(total, last + context) do
      batch.context_after[#batch.context_after + 1] = items[i]
    end

    batches[#batches + 1] = batch
    first = last + 1
  end

  return batches
end

--- Remove items whose id is in `done`, preserving order.
-- @param items array of {id=}
-- @param done set of id -> true
function M.pending_items(items, done)
  local out = {}
  for _, item in ipairs(items or {}) do
    if not (done and done[item.id]) then
      out[#out + 1] = item
    end
  end
  return out
end

--- Replan only the unfinished lines, over the pending list.
-- Finished neighbors drop out of the context window; that keeps the request
-- small and is intentional for resumed jobs.
function M.resume_plan(items, done, opts)
  local pending = M.pending_items(items, done)
  local batches = M.plan(pending, opts)
  return batches, pending
end

--- Total number of provider requests a plan will make.
function M.request_count(batches)
  return #(batches or {})
end

return M
