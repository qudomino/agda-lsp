if exists('b:current_syntax')
  finish
endif

runtime! syntax/rst.vim
unlet! b:current_syntax
syntax include @agdaCode syntax/agda.vim
unlet! b:current_syntax
syntax region agdaCodeBlock matchgroup=agdaCodeDelimiter start=/::\s*$/ end=/^\S\@=/ contains=@agdaCode containedin=ALLBUT,@agdaCode keepend
syntax sync fromstart
highlight default link agdaCodeDelimiter Comment

let b:current_syntax = 'lagda-rst'
