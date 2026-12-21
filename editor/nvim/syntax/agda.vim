if exists('b:current_syntax')
  finish
endif

syntax iskeyword @,48-57,33,35-39,42-45,47,58,60-63,92,94-96,124,126,192-255

syntax keyword agdaKeyword abstract codata coinductive constructor data do eta-equality field forall hiding import in inductive infix infixl infixr instance interleaved let macro module mutual no-eta-equality opaque open overlap pattern postulate primitive private public quote quoteTerm record renaming rewrite syntax tactic to unfolding unquote unquoteDecl unquoteDef using variable where with

syntax match agdaLineComment /\%(^\|[[:space:](){};.@"]\)\@1<=--.*$/ contains=@Spell
syntax region agdaBlockComment start=/{-/ end=/-}/ contains=agdaBlockComment,@Spell
syntax region agdaPragma start=/{-#/ end=/#-}/
syntax region agdaString start=/"/ skip=/\\./ end=/"/ oneline
syntax match agdaCharacter /'\%([^'\\]\|\\.\)'/
syntax region agdaHole start=/{!/ end=/!}/ contains=agdaHole,agdaKeyword,agdaLineComment,agdaBlockComment,agdaString,agdaCharacter
syntax match agdaHole /\%(^\|[[:space:](){};.@"]\)\@1<=?\%($\|[[:space:](){};.@"]\)\@=/

syntax sync fromstart

highlight default link agdaKeyword Keyword
highlight default link agdaLineComment Comment
highlight default link agdaBlockComment Comment
highlight default link agdaPragma PreProc
highlight default link agdaString String
highlight default link agdaCharacter Character

let b:current_syntax = 'agda'
