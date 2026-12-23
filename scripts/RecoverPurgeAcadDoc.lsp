;; RecoverPurgeAcadDoc.lsp
;; Copied to <StateDir>\acaddoc.lsp by RecoverPurgeRunner.ps1 while a batch is running.
;; AutoCAD auto-loads acaddoc.lsp in every drawing opened; for a recovered drawing
;; this hands over to RecoverPurge.lsp:RP-DOC-OPEN (purge, qsave, record, next).
(if (and (getenv "RP_ACTIVE")
         (= (getenv "RP_ACTIVE") "1")
         (getenv "RP_LSP")
         (/= (strcase (getvar "DWGNAME")) "STARTER.DWG"))
  (progn
    (load (getenv "RP_LSP"))
    (rp-doc-open)))
(princ)

