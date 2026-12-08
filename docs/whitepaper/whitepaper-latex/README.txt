OLO whitepaper, 7 December 2026, in the ACM proceedings template (acmart, sigconf; option nonacm)

Build
  Overleaf: upload this folder (or the zip) as a new project; the compiler is pdfLaTeX.
  MacTeX / TeX Live: cd into this folder and run   latexmk -pdf main.tex
  acmart and its Libertine fonts are part of TeX Live and MacTeX; nothing else is needed.

Files
  main.tex          the acmart preamble and title block (modelled on ACM's sample-sigconf.tex)
  abstract.tex, body.tex, appendix.tex, frontmatter.tex   the paper's text
  olo-references.bib   the 37 references, for ACM-Reference-Format (latexmk runs BibTeX)
  ACM-Reference-Format.bst   ACM's bibliography style, as shipped with acmart
  figures/          the two TikZ figures and their shared styles, drawn in the paper's fonts

Notes
  - "nonacm" drops the ACM copyright block, conference line and "ACM Reference Format", which are
    only for papers ACM publishes. Remove it only if the paper goes to an ACM venue.
  - The author is Limit Order Labs, with no affiliation line (acmart notes the missing affiliation
    only for ACM venues).
  - Keywords: on-chain limit order book, decentralized exchange, open matching, price safety, non-custodial
    trading, batch orders, EVM gas cost, agentic finance. CCS concepts are not set (not required with nonacm).
  - References use ACM's style (ACM-Reference-Format, BibTeX), ordered alphabetically, so their numbers
    differ from the doc and Notion versions; the .bib keys r1 to r37 are the doc's numbers.
  - Wide tables and both figures span the two columns; Table 3 stays in its column.
  - The derived numbers of Sections 2, 4 and 5 are checked by docs/whitepaper/check_figures.py in the
    contracts repository (Appendix B).
