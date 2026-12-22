# Anotace

Anotace popisuje, jak procedurou protékají ukazatele. Anotace pro `base` a `core` jsou v souboru
[annotations/core.txt](../../annotations/core.txt) a jsou součástí programu. Další soubory se přidávají přepínačem
`-annotations:<soubor>`, pozdější mají přednost.

Na každém řádku je jedna procedura, `#` začíná komentář:

```
core:strings.clone        return <- allocator
core:strings.split        return <- allocator, return^ <- s
base:runtime.append_elem  array^^ <- arg
base:runtime.mem_free_all free allocator
core:fmt.println
app.make_node             return <- allocator, return^ <- name
```

- Jméno má tvar `kolekce:cesta.procedura` pro `base`, `core` a `vendor`, pro vše ostatní `balíček.procedura`. Členy
  skupiny procedur se anotují zvlášť.
- `cíl <- zdroj` říká, že cíl může obsahovat ukazatele ze zdroje. Obojí jsou jména parametrů nebo výsledků. Jako zdroj
  jde použít i `context.allocator`.
- Každý výsledek je samostatný. `return.0` je první, `return.1` druhý a tak dále, `return` je zkratka pro `return.0`.
  Čárky oddělují toky, ne výsledky.
- Každá `^` je jedna dereference. `array^^` jsou prvky dynamického pole předaného ukazatelem, `s^` jsou prvky slice.
  Parametr použitý jako cíl potřebuje aspoň jednu `^`.
- `cíl <- {}` říká, že cíl žádné ukazatele neobsahuje. Výsledek, který by je obsahovat mohl, se musí uvést, jinak se
  volání hlásí jako neověřené.
- `free parametr` říká, že procedura uvolní arénu, na kterou parametr vede.
- Samotné jméno říká, že si procedura žádné ukazatele neponechá. Stačí, jen když je její výsledky nemohou obsahovat.

Volání bez anotace se hlásí jako neověřené jen tehdy, když dostane ukazatel do lokální paměti.
