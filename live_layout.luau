--!strict

export type Mode = "auto" | "right" | "bottom"
export type Direction = "right" | "down"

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
local function shares(tree: TabTree, pane: number, width: number, height: number): (number?, number?)
	if tree.pane then
		if tree.pane == pane then return width, height end
		return nil, nil
	end
	for i = 1, 2 do
		local child = tree[i]
		if child then
			local ratio = tree.ratio or 0.5
			local share = if i == 1 then ratio else 1 - ratio
			local x, y = shares(child, pane, if tree.split == "right" then width * share else width,
				if tree.split == "down" then height * share else height)
			if x and y then return x, y end
		end
	end
	return nil, nil
end

return { mode = mode, direction = direction, shares = shares }
