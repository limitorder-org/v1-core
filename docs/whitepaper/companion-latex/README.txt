OLO Book: cost model and gas measurements. Companion article to the OLO whitepaper, 7 December 2026,
in the ACM proceedings template (acmart, sigconf; option nonacm), as the whitepaper is.

Build
  Overleaf: upload this folder (or the zip) as a new project; the compiler is pdfLaTeX.
  MacTeX / TeX Live: cd into this folder and run   latexmk -pdf main.tex
  acmart and its Libertine fonts are part of TeX Live and MacTeX; nothing else is needed.

Files
  main.tex             the acmart preamble and title block (as the whitepaper's)
  abstract.tex, body.tex   the article's text
  olo-companion.bib    the 12 references, for ACM-Reference-Format (latexmk runs BibTeX)
  ACM-Reference-Format.bst   ACM's bibliography style, as shipped with acmart

Notes
  - Table and equation numbers are those of the doc version (Tables 1, 3.1, 3.2, 2, 4, 5, 6; equations 2.1 to 6.3).
  - References use ACM's style, ordered alphabetically, so their numbers differ from the doc version;
    the .bib keys c1 to c12 are the doc's numbers.
  - Every derived number is checked by docs/whitepaper/check_companion.py against the gas benches of the
    contracts repository (Section 7).
