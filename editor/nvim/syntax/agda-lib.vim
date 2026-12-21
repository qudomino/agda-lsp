if exists('b:current_syntax')
  finish
endif

syntax match agdaLibField /^[^[:space:]:][^:]*\ze\s*:/
syntax match agdaLibComment /--\s.*$/ contains=@Spell

highlight default link agdaLibField Keyword
highlight default link agdaLibComment Comment

let b:current_syntax = 'agda-lib'
