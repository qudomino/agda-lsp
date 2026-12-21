if exists('b:current_syntax')
  finish
endif

runtime! syntax/org.vim
unlet! b:current_syntax
syntax include @agdaCode syntax/agda.vim
unlet! b:current_syntax
syntax region agdaCodeBlock matchgroup=agdaCodeDelimiter start=/\c^\s*#+begin_src\s\+agda2\%(\s.*\)\?$/ end=/\c^\s*#+end_src/ contains=@agdaCode containedin=ALLBUT,@agdaCode keepend
syntax sync fromstart
highlight default link agdaCodeDelimiter Comment

let b:current_syntax = 'lagda-org'
