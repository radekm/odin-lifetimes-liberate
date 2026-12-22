# Anotace

Anotace popisuje, jak procedurou protékají ukazatele. Anotace pro `base` a `core` jsou v souboru
[annotations/core.txt](../../annotations/core.txt) a jsou součástí programu. Další soubory se přidávají přepínačem
`-annotations:<soubor>`, pozdější mají přednost.

Procedury s tělem anotace nepotřebují, odvodí se, i když jsou z jiných balíčků. Napsaná anotace má přednost, takže může
pomoct tam, kde nástroj tělu nerozumí.

Na každém řádku je jedna procedura, `#` začíná komentář:

```
core:strings.clone        return <- allocator
core:strings.split        return <- allocator, return^ <- s
base:runtime.append_elem  array^^ <- arg, grow array^
base:runtime.mem_free_all free allocator
core:fmt.println
app.make_node             return <- allocator, return^ <- name
app.register              {outside}^ <- node
```

- Jméno má tvar `kolekce:cesta.procedura` pro `base`, `core` a `vendor`, pro vše ostatní `balíček.procedura`. Členy
  skupiny procedur se anotují zvlášť.
- `cíl <- zdroj` říká, že cíl může obsahovat ukazatele ze zdroje. Obojí jsou jména parametrů nebo výsledků. `{outside}`
  je paměť, na kterou nevedou parametry: globální proměnné.
- `context` je také parametr: `return <- context.temp_allocator`, `free context.allocator`. Cílem být nemůže, protože
  změny provedené volanou procedurou volající nevidí.
- Každý výsledek je samostatný. `return.0` je první, `return.1` druhý a tak dále, `return` je zkratka pro `return.0`.
  Čárky oddělují toky, ne výsledky.
- Každá `^` je jedna dereference. `array^^` jsou prvky dynamického pole předaného ukazatelem, `s^` jsou prvky slice.
  Parametr použitý jako cíl potřebuje aspoň jednu `^`.
- `.pole` je pole struktury: `return <- state^.allocator`, `pair^.left <- value`. Z každé struktury se používá jen
  vnější pole, bez něj jsou myšlena všechna.
- `&` na začátku znamená ukazatel na pole místo toho, co je v něm uložené, viz [níže](#ukazatele-na-pole).
- `cíl <- {}` říká, že cíl žádné ukazatele neobsahuje. Výsledek, který by je obsahovat mohl, se musí uvést, jinak se
  volání hlásí jako neověřené.
- `free parametr` říká, že procedura uvolní arénu, na kterou parametr vede. I tady jde použít dereference:
  `free state^.allocator`.
- `grow cesta` říká, že dynamické pole nebo mapa na dané cestě alokuje z `context.allocator`, pokud ještě alokátor nemá:
  `grow array^`, `grow b^.buf`.
- `guard cesta` říká, že paměť alokovaná z alokátoru po volání se uvolní na konci bloku volajícího. Cesta je buď
  `context.temp_allocator`, nebo `return`, když je alokátor výsledkem.
- Samotné jméno říká, že si procedura žádné ukazatele neponechá. Stačí, jen když je její výsledky nemohou obsahovat.

Volání bez anotace se hlásí jako neověřené jen tehdy, když dostane ukazatel do lokální paměti. Počítá se i `context`,
pokud ho volací konvence předává, tedy ne u `proc "contextless"` a `proc "c"`.

## Ukazatele na pole

`&` znamená totéž co v Odinu. `^` se ale píše vždy, takže `state.arena` v Odinu je tady `state^.arena`.

```odin
State :: struct {
	arena:     virtual.Arena, // aréna je součástí struktury
	allocator: mem.Allocator, // ukazuje na arénu, která je někde jinde
}

get_allocator :: proc(state: ^State) -> mem.Allocator {
	return state.allocator
}

get_arena :: proc(state: ^State) -> ^virtual.Arena {
	return &state.arena
}

free_allocator :: proc(state: ^State) {
	free_all(state.allocator)
}

destroy_arena :: proc(state: ^State) {
	virtual.arena_destroy(&state.arena)
}
```

```
app.get_allocator         return <- state^.allocator
app.get_arena             return <- &state^.arena
app.free_allocator        free state^.allocator
app.destroy_arena         free &state^.arena
```

- `state^.allocator` je to, co je v poli uložené, takže výsledek `get_allocator` ukazuje na arénu, na kterou vede
  alokátor.
- `&state^.arena` je adresa pole, takže výsledek `get_arena` ukazuje dovnitř `state`. Bez `&` by výsledek ukazoval jen
  tam, kam ukazatele uložené v aréně, a vrácení `get_arena(&state)` pro lokální `state` by se nenahlásilo.
