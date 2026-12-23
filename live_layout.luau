--!strict

export type Mode = "auto" | "right" | "bottom"
export type Direction = "right" | "down"
type Divider = { id: number, dir: Direction, first: boolean, span: number }

local function mode(value: any): Mode?
	if value == "auto" or value == "right" or value == "bottom" then return value end
	return nil
end

local function direction(cols: number, rows: number, was_bottom: boolean): Direction
	if was_bottom then
		return if cols >= 93 and cols >= rows * 2 + 8 then "right" else "down"
	end
	return if cols < 85 or rows * 2 > cols then "down" else "right"
end

-- Recover the tab's dimensions from the block's share on each axis.
local function shares(tree: TabTree, pane: number, width: number, height: number): (number?, number?, Divider?)
	if tree.pane then
		if tree.pane == pane then return width, height, nil end
		return nil, nil, nil
	end
	for i = 1, 2 do
		local child = tree[i]
		if child then
			local ratio = tree.ratio or 0.5
			local share = if i == 1 then ratio else 1 - ratio
			local x, y, divider = shares(child, pane, if tree.split == "right" then width * share else width,
				if tree.split == "down" then height * share else height)
			if x and y then
				if child.pane == pane and tree.id and tree.split then
					divider = { id = tree.id, dir = tree.split :: Direction, first = i == 1,
						span = if tree.split == "right" then width else height }
				end
				return x, y, divider
			end
		end
	end
	return nil, nil, nil
end

local function local_share(share: number, span: number): number
	return if share >= span then 0.75 else math.clamp(share / span, 0.01, 0.99)
end

local function restore(cx: WindowCx, tab: number, pane: number, dir: Direction, share: number): boolean
	local layout = cx.session:layout(tab)
	if not layout then return false end
	local _, _, divider = shares(layout.root, pane, 1, 1)
	if not divider or divider.dir ~= dir then return false end
	local ratio = local_share(share, divider.span)
	return cx.layout:set_ratio(tab, divider.id, if divider.first then ratio else 1 - ratio)
end

return { mode = mode, direction = direction, shares = shares, local_share = local_share, restore = restore }
