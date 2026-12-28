;;; RecoverPurge.lsp
;;; Flow per chunk (all inside one acad.exe process):
;;;   1. RP-RUN in the starter drawing writes step_<idx>.scr (RECOVER "path" + blank line)
;;;      and starts it with SCRIPT.
;;;   2. When the recovered drawing opens, acaddoc.lsp (from the state dir, which the
;;;      runner adds to the support search path) calls RP-DOC-OPEN.
;;;   3. RP-DOC-OPEN writes work_<idx>.scr (ISAVEBAK 0 / DWG-PURGE-CONSOLE / QSAVE /
;;;      RP-AFTER / RP-NEXT) and starts it.  Unique script names are required because
;;;      AutoCAD locks the script file it is currently reading.
;;;   4. RP-NEXT starts step_<next>.scr for the next unfinished entry, or RP-FINISH.
;;; The blank line after the RECOVER path dismisses the optional
;;; "Press ENTER to continue:" prompt (audit found no errors); otherwise acaddoc has
;;; already switched to work_<idx>.scr before that line is ever read.
;;;
;;; Environment variables (set by RecoverPurgeRunner.ps1):
;;;   RP_CHUNK   chunk list, lines: <index>|<short ascii path with forward slashes>
;;;   RP_DONE    progress file appended per finished drawing: <index>|<after size>
;;;   RP_MARK    marker file written when the chunk is complete
;;;   RP_LOGDIR  folder for per-drawing command logs
;;;   RP_STATE   state folder (cur.txt, step_*.scr, work_*.scr)
;;;   RP_LSP     full path of this lsp file (forward slashes)
;;;   RP_ACTIVE  "1" while a chunk is running

(defun rp-state-path (name)
  (strcat (vl-string-translate "\\" "/" (getenv "RP_STATE")) "/" name))

(defun rp-read-file (path / f line lst)
  (if (setq f (open path "r"))
    (progn
      (while (setq line (read-line f))
        (setq line (vl-string-trim " \t\r" line))
        (if (/= line "") (setq lst (cons line lst))))
      (close f)))
  (reverse lst))

(defun rp-write-lines (path lines / f)
  (if (setq f (open path "w"))
    (progn
      (foreach l lines (write-line l f))
      (close f)
      T)
    nil))

(defun rp-done-idx (/ f line lst n)
  (if (setq f (open (getenv "RP_DONE") "r"))
    (progn
      (while (setq line (read-line f))
        (if (setq n (atoi line)) (setq lst (cons n lst))))
      (close f)))
  lst)

(defun rp-finish (/ f)
  (if (setq f (open (getenv "RP_MARK") "w"))
    (progn (write-line "DONE" f) (close f)))
  ;; try to exit cleanly so AutoCAD persists its profile/dialog preferences
  (vl-catch-all-apply 'command (list "_.QUIT"))
  (princ))

;; Write step_<idx>.scr for one drawing, update cur.txt, return the script path.
(defun rp-write-step (idx sp / scr state)
  (setq state (vl-string-translate "\\" "/" (getenv "RP_STATE")))
  (setq scr (strcat state "/step_" (itoa idx) ".scr"))
  (if (rp-write-lines scr
        (list
          "(setvar \"LOGFILEMODE\" 1)"
          (strcat "(setvar \"LOGFILEPATH\" \"" (vl-string-translate "\\" "/" (getenv "RP_LOGDIR")) "\")")
          "FILEDIA"
          "0"
          "RECOVER"
          (strcat "\"" sp "\"")
          ""))
    (progn
      (rp-write-lines (strcat state "/cur.txt") (list (strcat (itoa idx) "|" sp)))
      scr)
    nil))

;; Called from work_<idx>.scr right after QSAVE.
(defun rp-after (idx sp / a f)
  (setq a (vl-file-size sp))
  (if (setq f (open (getenv "RP_DONE") "a"))
    (progn
      (write-line (strcat (itoa idx) "|" (if a (itoa a) "0")) f)
      (close f)))
  (princ))

;; Called from work_<idx>.scr as the last line: start the next RECOVER or finish.
(defun rp-next (/ lines done ln i s nidx nsp scr)
  (setq lines (rp-read-file (getenv "RP_CHUNK")))
  (setq done (rp-done-idx))
  (setq nidx nil)
  (foreach ln lines
    (setq i (atoi ln))
    (setq s (substr ln (+ 2 (strlen (itoa i)))))
    (if (and (null nidx) (not (member i done)))
      (setq nidx i nsp s)))
  (if nidx
    (progn
      (setq scr (rp-write-step nidx nsp))
      (if scr (command "_.SCRIPT" scr)))
    (rp-finish))
  (princ))

;; Called by acaddoc.lsp when a recovered drawing has just opened.
(defun rp-doc-open (/ cur idx sp scr lines)
  (setq cur (car (rp-read-file (rp-state-path "cur.txt"))))
  (if cur
    (progn
      (setq idx (atoi cur))
      (setq sp (substr cur (+ 2 (strlen (itoa idx)))))
      (setq scr (rp-state-path (strcat "work_" (itoa idx) ".scr")))
      (if (= (getenv "RP_PURGE_NATIVE") "1")
        (setq lines
          (list
            "(setvar \"ISAVEBAK\" 0)"
            "_.-PURGE"
            "Regapps"
            "*"
            "N"
            "_.-PURGE"
            "All"
            "*"
            "N"
            "_.QSAVE"
            (strcat "(rp-after " (itoa idx) " \"" sp "\")")
            "(rp-next)"))
        (setq lines
          (list
            "(setvar \"ISAVEBAK\" 0)"
            "DWG-PURGE-CONSOLE"
            "QSAVE"
            (strcat "(rp-after " (itoa idx) " \"" sp "\")")
            "(rp-next)")))
      (if (rp-write-lines scr lines)
        (command "_.SCRIPT" scr))))
  (princ))

;; Entry point from boot.scr in the starter drawing.
(defun c:RP-RUN (/ lines first idx sp scr)
  ;; suppress Proxy Information dialogs that would block a scripted run
  (vl-catch-all-apply 'setvar (list "PROXYNOTICE" 0))
  (setq lines (rp-read-file (getenv "RP_CHUNK")))
  (if lines
    (progn
      (setq first (car lines))
      (setq idx (atoi first))
      (setq sp (substr first (+ 2 (strlen (itoa idx)))))
      (setq scr (rp-write-step idx sp))
      (if scr (command "_.SCRIPT" scr)))
    (rp-finish))
  (princ))

(princ "\nRecoverPurge.lsp loaded.")
(princ)

