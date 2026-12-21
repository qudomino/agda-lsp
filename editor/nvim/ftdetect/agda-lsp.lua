local literate = { md = "md", tex = "tex", rst = "rst", org = "org", typ = "typ", tree = "tree" }

local patterns = {}
for extension, name in pairs(literate) do
  patterns[".*%.lagda%." .. extension] = { "lagda-" .. name, { priority = 10 } }
end

vim.filetype.add({
  extension = { agda = "agda", lagda = "lagda-tex", ["agda-lib"] = "agda-lib" },
  pattern = patterns,
})
