if exists('b:current_syntax')
  finish
endif

runtime! syntax/markdown.vim
unlet! b:current_syntax
syntax include @agdaCode syntax/agda.vim
unlet! b:current_syntax
syntax region agdaCodeBlock matchgroup=agdaCodeDelimiter start=/^\s*```\s*agda\s*$/ end=/^\s*```\s*$/ contains=@agdaCode containedin=ALLBUT,@agdaCode keepend
syntax sync fromstart
highlight default link agdaCodeDelimiter Comment

let b:current_syntax = 'lagda-md'
