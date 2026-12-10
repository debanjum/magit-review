;;; magit-review-cli.el --- Daemonless CLI for magit-review -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Debanjum

;; Author: Debanjum
;; SPDX-License-Identifier: Apache-2.0

;; This file is not part of GNU Emacs.

;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at
;;
;;     http://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.

;;; Commentary:

;; Command line interface used by agents and by the git post-rewrite
;; hook.  Its launcher (bin/magit-review in a checkout, or one written
;; by `magit-review-install-cli') runs it in `emacs --batch'.  It shares
;; all storage and anchoring logic with the Magit front-end through
;; `magit-review-core'.  Run "magit-review help" for usage.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'magit-review-core)

(define-error 'magit-review-cli-usage "Usage error" 'magit-review-error)

(defconst magit-review-cli--usage
  "Usage: magit-review [-C DIR] [--json] COMMAND [ARGS]

Local, per-commit code review threads shared with Emacs/Magit.
TARGET is a commit (HEAD, abc123, main~2) or a range (A..B, A...B).
THREAD / COMMENT ids may be abbreviated to a unique prefix (min 4).

Reading:
  list                         Reviews with open/resolved/outdated counts
  threads [TARGET] [--status open|resolved|all] [--all] [--needs-reply]
                               Threads (default: open ones in all reviews).
                               --needs-reply keeps only threads whose
                               latest comment is by someone else than you
                               (--author, $MAGIT_REVIEW_AUTHOR, user.name)
  show THREAD [--context N] [--max-lines N]
                               Thread with what it refers to: the diff
                               around a line; the file's changes for a
                               file thread; the full commit message(s)
                               and diffstat for a commit thread
  diff [TARGET]                Diff with old/new line numbers and threads
                               inline (use it to find line numbers)

Writing (author: --author, else $MAGIT_REVIEW_AUTHOR, else git user.name):
  comment TARGET [--file PATH [--line N | --lines A-B] [--old]] BODY-OPT
                               New thread on a line/region (new side by
                               default; --old for removed lines; prefix
                               an endpoint to pick its side, as in
                               --lines old:12-new:14), a file (--file
                               only) or the whole commit (no --file)
  reply THREAD BODY-OPT        Reply inline to a thread
  resolve THREAD [BODY-OPT]    Resolve, optionally with a final comment
  reopen THREAD [BODY-OPT]     Reopen, optionally with a comment
  edit COMMENT BODY-OPT        Replace a comment's body
  delete THREAD|COMMENT        Delete a thread or a single comment

  BODY-OPT is one of: -m TEXT, --body-file FILE, --stdin

Maintenance:
  reanchor                     Detect amended/rebased commits and carry
                               their threads forward (no hook needed)
  reanchor --from OLD --to NEW Carry threads from OLD to NEW explicitly
  reanchor --stdin             Read \"OLD NEW\" lines (git post-rewrite)
  install-hook [--force]       Install the git post-rewrite hook
  uninstall-hook               Remove it
  path                         Print the review store directory
                               (--json adds where the location came from)

Global options:
  -C DIR        Run as if started in DIR
  --store-dir D Use D for review stores: `in-repo' or a base directory
                (overrides $MAGIT_REVIEW_DIR and git config magit-review.dir)
  --json        Machine readable JSON output
  --quiet       Suppress non-error output
"
  "Usage text of the CLI.")

(defvar magit-review-cli--json nil "Non-nil when --json was given.")
(defvar magit-review-cli--quiet nil "Non-nil when --quiet was given.")

;;;; Output

(defun magit-review-cli--print (fmt &rest args)
  "Print FMT formatted with ARGS and a newline to stdout."
  (unless magit-review-cli--quiet
    (princ (concat (apply #'format fmt args) "\n"))))

(defun magit-review-cli--print-json (value)
  "Print VALUE as JSON to stdout."
  (princ (magit-review-json-encode value)))

(defun magit-review-cli--print-json-array (list)
  "Print LIST as a JSON array to stdout (\"[]\" when empty)."
  (if list (magit-review-cli--print-json list) (princ "[]\n")))

(defun magit-review-cli--short (sha)
  "Abbreviate SHA."
  (if (and (stringp sha) (> (length sha) 8)) (substring sha 0 8) (or sha "")))

(defun magit-review-cli--key-label (key)
  "Abbreviate review KEY."
  (mapconcat #'magit-review-cli--short (split-string key "\\.\\.") ".."))

(defun magit-review-cli--first-line (s &optional width)
  "Return the first line of S truncated to WIDTH."
  (truncate-string-to-width (car (split-string (or s "") "\n")) (or width 72) nil nil "…"))

(defun magit-review-cli--indent (s prefix)
  "Prefix each line of S with PREFIX."
  (mapconcat (lambda (l) (concat prefix l)) (split-string (or s "") "\n") "\n"))

(defun magit-review-cli--thread-flags (thread)
  "Return status flags string for THREAD."
  (concat (if (magit-review-open-p thread) "open" "resolved")
          (if (plist-get thread :outdated) " outdated" "")))

(defun magit-review-cli--print-thread-summary (key thread)
  "Print a compact summary of THREAD in review KEY."
  (let* ((comments (plist-get thread :comments))
         (first (car comments))
         (last (car (last comments))))
    (magit-review-cli--print "%s  [%s]  %s  %s  (%d comment%s)"
                             (plist-get thread :id)
                             (magit-review-cli--thread-flags thread)
                             (magit-review-cli--key-label key)
                             (magit-review-anchor-label (plist-get thread :anchor))
                             (length comments) (if (= 1 (length comments)) "" "s"))
    (magit-review-cli--print "    %s: %s" (plist-get first :author)
                             (magit-review-cli--first-line (plist-get first :body)))
    (unless (eq first last)
      (magit-review-cli--print "    └ %s: %s" (plist-get last :author)
                               (magit-review-cli--first-line (plist-get last :body))))))

(defun magit-review-cli--print-comments (thread)
  "Print all comments of THREAD."
  (dolist (c (plist-get thread :comments))
    (magit-review-cli--print "\n--- %s · %s · %s%s" (plist-get c :author)
                             (magit-review-format-age (plist-get c :created_at))
                             (plist-get c :id)
                             (if (plist-get c :edited_at) " (edited)" ""))
    (magit-review-cli--print "%s" (plist-get c :body))))

(defun magit-review-cli--format-line (l &optional mark)
  "Format parsed diff line L with line numbers, marked with MARK."
  (format "%s%5s %5s │%c%s" (or mark "  ")
          (or (plist-get l :old) "") (or (plist-get l :new) "")
          (plist-get l :kind) (plist-get l :text)))

(defun magit-review-cli--line-json (l)
  "Return parsed diff line L as a JSON-friendly plist."
  (list :kind (string (plist-get l :kind)) :old (plist-get l :old)
        :new (plist-get l :new) :text (plist-get l :text)))

;;;; Argument parsing

(defconst magit-review-cli--options
  '(("-C" . dir) ("--json" . nil) ("--quiet" . nil) ("-q" . nil)
    ("--author" . author) ("-m" . message) ("--message" . message)
    ("--body-file" . body-file) ("--stdin" . nil) ("--file" . file)
    ("--line" . line) ("--lines" . lines) ("--old" . nil)
    ("--status" . status) ("--all" . nil) ("--context" . context)
    ("--max-lines" . max-lines) ("--store-dir" . store-dir) ("--needs-reply" . nil)
    ("--from" . from) ("--to" . to) ("--force" . nil)
    ("-h" . nil) ("--help" . nil))
  "Known options; the cdr names the value of options taking an argument.")

(defun magit-review-cli--usage-error (fmt &rest args)
  "Signal a usage error with FMT and ARGS."
  (signal 'magit-review-cli-usage (list (apply #'format fmt args))))

(defun magit-review-cli--parse (args)
  "Parse ARGS into (POSITIONAL . OPTIONS-ALIST)."
  (let (positional options)
    (while args
      (let* ((arg (pop args))
             (eq-pos (and (string-prefix-p "--" arg) (string-search "=" arg)))
             (name (if eq-pos (substring arg 0 eq-pos) arg))
             (inline (and eq-pos (substring arg (1+ eq-pos))))
             (spec (assoc name magit-review-cli--options)))
        (cond
         ((equal arg "--") (setq positional (append (reverse args) positional)
                                 args nil))
         ((and (string-prefix-p "-" arg) (> (length arg) 1) (not spec))
          (magit-review-cli--usage-error "Unknown option %s" arg))
         ((null spec) (push arg positional))
         ((cdr spec)
          (let ((value (or inline (pop args))))
            (unless value (magit-review-cli--usage-error "%s needs a value" name))
            (push (cons name value) options)))
         (t (push (cons name t) options)))))
    (cons (nreverse positional) options)))

(defun magit-review-cli--opt (options &rest names)
  "Return the value of the first of NAMES present in OPTIONS."
  (cl-some (lambda (n) (cdr (assoc n options))) names))

(defun magit-review-cli--body (options &optional optional)
  "Return the comment body from OPTIONS; nil if OPTIONAL and absent."
  (let ((m (magit-review-cli--opt options "-m" "--message"))
        (f (magit-review-cli--opt options "--body-file"))
        (stdin (magit-review-cli--opt options "--stdin")))
    (cond
     (m m)
     (f (with-temp-buffer
          (let ((coding-system-for-read 'utf-8))
            (insert-file-contents (if (equal f "-") "/dev/stdin" f)))
          (buffer-string)))
     (stdin (magit-review-cli--read-stdin))
     (optional nil)
     (t (magit-review-cli--usage-error "Missing body: pass -m TEXT, --body-file FILE or --stdin")))))

(defun magit-review-cli--read-stdin ()
  "Return all of stdin as a string."
  (with-temp-buffer
    (let ((coding-system-for-read 'utf-8))
      (insert-file-contents "/dev/stdin"))
    (buffer-string)))

(defun magit-review-cli--author (root options)
  "Return the author from OPTIONS, the environment or git config in ROOT."
  (or (magit-review-cli--opt options "--author")
      (let ((env (getenv "MAGIT_REVIEW_AUTHOR")))
        (and env (not (string-empty-p env)) env))
      (magit-review--git-string root "config" "user.name")
      (user-login-name)))

(defun magit-review-cli--id-arg (positional what)
  "Return the id argument for WHAT from POSITIONAL."
  (let ((id (car positional)))
    (unless id (magit-review-cli--usage-error "Missing %s id" what))
    (when (< (length id) 4)
      (magit-review-cli--usage-error "Id %s is too short (use at least 4 characters)" id))
    id))

;;;; Commands

(defun magit-review-cli--counts (review)
  "Return (OPEN RESOLVED OUTDATED) counts of REVIEW."
  (let ((threads (plist-get review :threads)))
    (list (cl-count-if #'magit-review-open-p threads)
          (cl-count-if-not #'magit-review-open-p threads)
          (cl-count-if (lambda (th) (and (magit-review-open-p th) (plist-get th :outdated)))
                       threads))))

(defun magit-review-cli--cmd-list (root _positional _options)
  "List reviews in ROOT."
  (let ((reviews (cl-loop for key in (magit-review-list-keys root)
                          for review = (magit-review-read root key)
                          when review collect (cons key review))))
    (setq reviews (sort reviews (lambda (a b) (string> (or (plist-get (cdr a) :updated_at) "")
                                                       (or (plist-get (cdr b) :updated_at) "")))))
    (if magit-review-cli--json
        (magit-review-cli--print-json-array
         (mapcar (lambda (entry)
                   (pcase-let ((`(,open ,resolved ,outdated) (magit-review-cli--counts (cdr entry))))
                     (list :key (car entry) :target (plist-get (cdr entry) :target)
                           :open open :resolved resolved :outdated outdated
                           :updated_at (plist-get (cdr entry) :updated_at))))
                 reviews))
      (if (null reviews)
          (magit-review-cli--print "No reviews.")
        (dolist (entry reviews)
          (pcase-let ((`(,open ,resolved ,outdated) (magit-review-cli--counts (cdr entry))))
            (magit-review-cli--print "%-18s %d open, %d resolved%s  %s"
                                     (magit-review-cli--key-label (car entry)) open resolved
                                     (if (> outdated 0) (format ", %d outdated" outdated) "")
                                     (magit-review-cli--first-line
                                      (plist-get (plist-get (cdr entry) :target) :subject) 60))))))))

(defun magit-review-cli--cmd-threads (root positional options)
  "List threads in ROOT, optionally of the target in POSITIONAL.
OPTIONS select the status and author."
  (let* ((status (cond ((magit-review-cli--opt options "--all") "all")
                       ((magit-review-cli--opt options "--status"))
                       (t "open")))
         (key (and (car positional)
                   (magit-review-target-key (magit-review-resolve-target root (car positional)))))
         (me (and (magit-review-cli--opt options "--needs-reply")
                  (magit-review-cli--author root options)))
         (entries (cl-remove-if-not
                   (lambda (e)
                     (and (or (null key) (equal key (car e)))
                          (or (null me) (magit-review-awaiting-reply-p (nth 2 e) me))
                          (pcase status
                            ("all" t)
                            ("open" (magit-review-open-p (nth 2 e)))
                            ("resolved" (not (magit-review-open-p (nth 2 e))))
                            (_ (magit-review-cli--usage-error "Bad --status %s" status)))))
                   (magit-review-all-threads root))))
    (if magit-review-cli--json
        (magit-review-cli--print-json-array
         (mapcar (lambda (e) (append (list :review (car e)
                                           :target (plist-get (nth 1 e) :target)
                                           :last_author (magit-review-last-author (nth 2 e)))
                                     (nth 2 e)))
                 entries))
      (if (null entries)
          (magit-review-cli--print "No %sthreads%s." (if (equal status "all") "" (concat status " "))
                                   (if me (format " awaiting a reply from %s" me) ""))
        (dolist (e entries)
          (magit-review-cli--print-thread-summary (car e) (nth 2 e)))))))

(defun magit-review-cli--context (root target thread n)
  "Return (KIND . LINES) of context for THREAD in ROOT's TARGET.
The context has N lines around the anchor.  KIND is `diff' when the
anchor is in the diff, `file' otherwise."
  (let* ((anchor (plist-get thread :anchor))
         (files (magit-review-target-diff root target n)))
    (pcase (plist-get anchor :kind)
      ((or "commit" "file") nil)
      (_
       (let* ((file (magit-review-diff-file files (plist-get anchor :path)))
              (lines (and file (magit-review-diff-file-lines file)))
              (first (cl-position-if
                      (lambda (l) (magit-review-line-in-anchor-p
                                   anchor (plist-get l :kind) (plist-get l :old) (plist-get l :new)))
                      lines))
              (last (cl-position-if
                     (lambda (l) (magit-review-line-in-anchor-p
                                  anchor (plist-get l :kind) (plist-get l :old) (plist-get l :new)))
                     lines :from-end t)))
         (if first
             (cons 'diff
                   (cl-loop for i from (max 0 (- first n)) to (min (1- (length lines)) (+ last n))
                            for l = (nth i lines)
                            collect (plist-put (copy-sequence l) :anchored (<= first i last))))
           (let* ((new (plist-get anchor :new))
                  (range (or new (plist-get anchor :old)))
                  (rev (if new (plist-get target :tip) (plist-get target :base)))
                  (path (if new (plist-get anchor :path) (plist-get anchor :old_path)))
                  (content (magit-review--file-lines root rev path)))
             (when (and content range)
               (cons 'file
                     (cl-loop for i from (max 1 (- (plist-get range :start) n))
                              to (min (length content) (+ (plist-get range :end) n))
                              collect (list :kind ?\s :text (aref content (1- i))
                                            :old (and (not new) i) :new (and new i)
                                            :anchored (<= (plist-get range :start) i
                                                          (plist-get range :end)))))))))))))

(defun magit-review-cli--count (lines kind)
  "Count parsed diff LINES of KIND."
  (cl-count kind lines :key (lambda (l) (plist-get l :kind))))

(defun magit-review-cli--file-summary (root target anchor n max-lines)
  "Summarize the changes to ANCHOR's file in ROOT's TARGET.
Hunks have N context lines; at most MAX-LINES diff lines are included
\(0 means no limit).  Later hunks keep their header and counts."
  (let* ((files (magit-review-target-diff root target n))
         (f (or (magit-review-diff-file files (plist-get anchor :path))
                (magit-review-diff-file files (plist-get anchor :old_path)))))
    (if (null f)
        (list :path (plist-get anchor :path) :old_path (plist-get anchor :old_path)
              :status "unchanged" :binary nil :added 0 :deleted 0 :hunks nil :truncated nil)
      (let* ((budget (if (> max-lines 0) max-lines most-positive-fixnum))
             (all (magit-review-diff-file-lines f))
             (truncated nil)
             (hunks
              (mapcar
               (lambda (h)
                 (let* ((lines (plist-get h :lines))
                        (k (min budget (length lines))))
                   (setq budget (- budget k))
                   (when (< k (length lines)) (setq truncated t))
                   (list :header (plist-get h :header)
                         :old_start (plist-get h :old-start) :old_count (plist-get h :old-count)
                         :new_start (plist-get h :new-start) :new_count (plist-get h :new-count)
                         :added (magit-review-cli--count lines ?+)
                         :deleted (magit-review-cli--count lines ?-)
                         :total_lines (length lines)
                         :lines (seq-take lines k))))
               (plist-get f :hunks))))
        (list :path (plist-get f :path) :old_path (plist-get f :old-path)
              :status (plist-get f :status) :binary (and (plist-get f :binary) t)
              :added (magit-review-cli--count all ?+) :deleted (magit-review-cli--count all ?-)
              :hunks hunks :truncated truncated)))))

(defun magit-review-cli--commit-summary (root target)
  "Return full messages and diffstat of the commit(s) in ROOT's TARGET."
  (let* ((tip (plist-get target :tip))
         (base (plist-get target :base))
         (range-p (equal (plist-get target :type) "range"))
         (log (apply #'magit-review--git root "log" "--no-color"
                     "--format=%H%x00%an <%ae>%x00%aI%x00%B%x1e"
                     (if range-p (list "--reverse" (concat base ".." tip)) (list "-1" tip))))
         (commits (cl-loop for rec in (split-string log "\x1e" t)
                           for fields = (split-string (string-trim-left rec) "\0")
                           when (>= (length fields) 4)
                           collect (let ((msg (string-trim (nth 3 fields))))
                                     (list :sha (nth 0 fields) :author (nth 1 fields)
                                           :author_date (nth 2 fields)
                                           :subject (car (split-string msg "\n"))
                                           :message msg))))
         (files (magit-review-target-diff root target 0))
         (stat (mapcar (lambda (f)
                         (let ((lines (magit-review-diff-file-lines f)))
                           (list :path (plist-get f :path) :old_path (plist-get f :old-path)
                                 :status (plist-get f :status)
                                 :binary (and (plist-get f :binary) t)
                                 :added (and (not (plist-get f :binary))
                                             (magit-review-cli--count lines ?+))
                                 :deleted (and (not (plist-get f :binary))
                                               (magit-review-cli--count lines ?-)))))
                       files)))
    (list :commits commits
          :stat stat
          :files_changed (length stat)
          :insertions (apply #'+ 0 (delq nil (mapcar (lambda (x) (plist-get x :added)) stat)))
          :deletions (apply #'+ 0 (delq nil (mapcar (lambda (x) (plist-get x :deleted)) stat)))
          :stat_text (string-trim-right
                      (magit-review--git root "diff" "--no-color" "--no-ext-diff" "-M"
                                         "--stat=100" (or base (magit-review--empty-tree root))
                                         tip "--")))))

(defun magit-review-cli--print-file-summary (file max-lines)
  "Print FILE summary as produced by `magit-review-cli--file-summary'.
MAX-LINES is the line budget, mentioned when output was truncated."
  (let ((hunks (plist-get file :hunks)))
    (magit-review-cli--print
     "\nFile: %s%s (%s)%s"
     (plist-get file :path)
     (if (and (plist-get file :old_path)
              (not (equal (plist-get file :old_path) (plist-get file :path))))
         (format " (from %s)" (plist-get file :old_path))
       "")
     (plist-get file :status)
     (cond ((plist-get file :binary) ", binary")
           ((equal (plist-get file :status) "unchanged") ", not changed by this target")
           (t (format "  +%d -%d in %d hunk%s" (plist-get file :added) (plist-get file :deleted)
                      (length hunks) (if (= 1 (length hunks)) "" "s")))))
    (when hunks
      (magit-review-cli--print "\n  old   new │"))
    (dolist (h hunks)
      (let ((lines (plist-get h :lines))
            (total (plist-get h :total_lines)))
        (magit-review-cli--print "%s  (+%d -%d)%s" (plist-get h :header)
                                 (plist-get h :added) (plist-get h :deleted)
                                 (if (null lines) "  [not shown]" ""))
        (dolist (l lines)
          (magit-review-cli--print "%s" (magit-review-cli--format-line l)))
        (when (and lines (< (length lines) total))
          (magit-review-cli--print "  … %d more lines in this hunk" (- total (length lines))))))
    (when (plist-get file :truncated)
      (magit-review-cli--print "\n(Truncated at %d diff lines; use --max-lines 0 for everything.)"
                               max-lines))))

(defun magit-review-cli--print-commit-summary (commit)
  "Print COMMIT summary as produced by `magit-review-cli--commit-summary'."
  (dolist (c (plist-get commit :commits))
    (magit-review-cli--print "\ncommit %s\nAuthor: %s\nDate:   %s\n\n%s"
                             (plist-get c :sha) (plist-get c :author) (plist-get c :author_date)
                             (magit-review-cli--indent (plist-get c :message) "    ")))
  (magit-review-cli--print "\n%s" (plist-get commit :stat_text)))

(defun magit-review-cli--cmd-show (root positional options)
  "Show the thread in POSITIONAL from ROOT with what it refers to.
OPTIONS set how much context to include."
  (pcase-let* ((id (magit-review-cli--id-arg positional "thread"))
               (`(,key ,review ,thread) (magit-review-find-thread root id))
               (target (plist-get review :target))
               (anchor (plist-get thread :anchor))
               (n (string-to-number (or (magit-review-cli--opt options "--context") "3")))
               (max-lines (string-to-number (or (magit-review-cli--opt options "--max-lines") "120")))
               (kind (plist-get anchor :kind))
               (context (and (equal kind "line")
                             (condition-case nil
                                 (magit-review-cli--context root target thread n)
                               (magit-review-error nil))))
               (file (and (equal kind "file")
                          (condition-case nil
                              (magit-review-cli--file-summary root target anchor n max-lines)
                            (magit-review-error nil))))
               (commit (and (equal kind "commit")
                            (condition-case nil
                                (magit-review-cli--commit-summary root target)
                              (magit-review-error nil)))))
    (if magit-review-cli--json
        (magit-review-cli--print-json
         (append (list :review key :target target)
                 thread
                 (list :context_kind (cond (context (symbol-name (car context)))
                                           (file "file_diff")
                                           (commit "commit"))
                       :context (mapcar (lambda (l)
                                          (append (magit-review-cli--line-json l)
                                                  (list :anchored (and (plist-get l :anchored) t))))
                                        (cdr context)))
                 (when file
                   (list :file (plist-put (copy-sequence file) :hunks
                                          (mapcar (lambda (h)
                                                    (plist-put (copy-sequence h) :lines
                                                               (mapcar #'magit-review-cli--line-json
                                                                       (plist-get h :lines))))
                                                  (plist-get file :hunks)))))
                 (when commit
                   (list :commit (cl-loop for (k v) on commit by #'cddr
                                          unless (eq k :stat_text) append (list k v))))))
      (magit-review-cli--print "Thread %s [%s] on %s %s"
                               (plist-get thread :id)
                               (magit-review-cli--thread-flags thread)
                               (magit-review-cli--key-label key)
                               (magit-review-cli--first-line (plist-get target :subject) 60))
      (magit-review-cli--print "Anchor: %s%s"
                               (magit-review-anchor-label anchor)
                               (if (equal (plist-get thread :status) "resolved")
                                   (format "  (resolved by %s)" (or (plist-get thread :resolved_by) "?"))
                                 ""))
      (cond
       (context
        (magit-review-cli--print "%s" (if (eq (car context) 'diff)
                                          "\n  old   new │"
                                        "\n  (not part of the diff; file content)"))
        (dolist (l (cdr context))
          (magit-review-cli--print "%s" (magit-review-cli--format-line
                                         l (if (plist-get l :anchored) "> " "  ")))))
       (file (magit-review-cli--print-file-summary file max-lines))
       (commit (magit-review-cli--print-commit-summary commit))
       ((plist-get thread :snippet)
        (magit-review-cli--print "\nOriginal snippet:\n%s"
                                 (magit-review-cli--indent
                                  (string-join (plist-get thread :snippet) "\n") "  "))))
      (when (and (plist-get thread :outdated) (plist-get thread :snippet) context)
        (magit-review-cli--print "\nOutdated; originally commented code:\n%s"
                                 (magit-review-cli--indent
                                  (string-join (plist-get thread :snippet) "\n") "  ")))
      (magit-review-cli--print-comments thread))))

(defun magit-review-cli--print-diff-threads (threads prefix)
  "Print one-line summaries of THREADS indented by PREFIX."
  (dolist (th threads)
    (let* ((cs (plist-get th :comments))
           (c (car cs)))
      (magit-review-cli--print "%s╭─ %s [%s] %s: %s%s" prefix (plist-get th :id)
                               (magit-review-cli--thread-flags th)
                               (plist-get c :author)
                               (magit-review-cli--first-line (plist-get c :body) 60)
                               (if (cdr cs) (format "  (+%d replies)" (1- (length cs))) "")))))

(defun magit-review-cli--anchor-kind-p (thread kind)
  "Return non-nil if THREAD's anchor is of KIND."
  (equal (plist-get (plist-get thread :anchor) :kind) kind))

(defun magit-review-cli--diff-json (key target files threads)
  "Return the JSON value for `diff --json'.
KEY and TARGET identify the review, FILES are its parsed diff and
THREADS its threads."
  (list :review key :target target
        :files (mapcar
                (lambda (f)
                  (list :path (plist-get f :path)
                        :old_path (plist-get f :old-path)
                        :status (plist-get f :status)
                        :binary (and (plist-get f :binary) t)
                        :hunks (mapcar (lambda (h)
                                         (list :header (plist-get h :header)
                                               :lines (mapcar #'magit-review-cli--line-json
                                                              (plist-get h :lines))))
                                       (plist-get f :hunks))))
                files)
        :threads threads))

(defun magit-review-cli--cmd-diff (root positional options)
  "Print the numbered diff of the target in POSITIONAL with its threads.
ROOT is the repository, OPTIONS the parsed options."
  (let* ((target (magit-review-resolve-target root (or (car positional) "HEAD")))
         (key (magit-review-target-key target))
         (threads (plist-get (magit-review-read root key) :threads))
         (n (string-to-number (or (magit-review-cli--opt options "--context") "3")))
         (files (magit-review-target-diff root target n))
         (placed nil))
    (if magit-review-cli--json
        (magit-review-cli--print-json (magit-review-cli--diff-json key target files threads))
      (magit-review-cli--print "%s %s  %s" (plist-get target :type)
                               (magit-review-cli--key-label key)
                               (or (plist-get target :subject) ""))
      (let ((ths (cl-remove-if-not (lambda (th) (magit-review-cli--anchor-kind-p th "commit"))
                                   threads)))
        (setq placed (append ths placed))
        (magit-review-cli--print-diff-threads ths ""))
      (dolist (f files)
        (let* ((fthreads (cl-remove-if-not
                          (lambda (th)
                            (let ((a (plist-get th :anchor)))
                              (or (equal (plist-get a :path) (plist-get f :path))
                                  (and (plist-get f :old-path)
                                       (equal (plist-get a :old_path) (plist-get f :old-path))))))
                          threads))
               (file-threads (cl-remove-if-not
                              (lambda (th) (magit-review-cli--anchor-kind-p th "file"))
                              fthreads))
               (line-threads (cl-remove-if-not
                              (lambda (th) (magit-review-cli--anchor-kind-p th "line"))
                              fthreads)))
          (magit-review-cli--print "\n=== %s%s (%s)" (plist-get f :path)
                                   (if (and (plist-get f :old-path)
                                            (not (equal (plist-get f :old-path)
                                                        (plist-get f :path))))
                                       (format " (from %s)" (plist-get f :old-path))
                                     "")
                                   (plist-get f :status))
          (setq placed (append file-threads placed))
          (magit-review-cli--print-diff-threads file-threads "")
          (dolist (h (plist-get f :hunks))
            (magit-review-cli--print "%s" (plist-get h :header))
            (let ((lines (plist-get h :lines)))
              (while lines
                (let* ((l (pop lines))
                       (here (cl-remove-if-not
                              (lambda (th)
                                (let ((a (plist-get th :anchor)))
                                  (and (not (memq th placed))
                                       (magit-review-line-in-anchor-p
                                        a (plist-get l :kind) (plist-get l :old) (plist-get l :new))
                                       ;; Show below the last anchored line of the hunk.
                                       (not (cl-some
                                             (lambda (l2)
                                               (magit-review-line-in-anchor-p
                                                a (plist-get l2 :kind) (plist-get l2 :old)
                                                (plist-get l2 :new)))
                                             lines)))))
                              line-threads)))
                  (magit-review-cli--print "%s" (magit-review-cli--format-line l))
                  (setq placed (append here placed))
                  (magit-review-cli--print-diff-threads here "              ")))))))
      (when-let* ((rest (cl-remove-if (lambda (th) (memq th placed)) threads)))
        (magit-review-cli--print "\n=== Threads outside the shown diff")
        (dolist (th rest)
          (magit-review-cli--print "%s" (magit-review-anchor-label (plist-get th :anchor)))
          (magit-review-cli--print-diff-threads (list th) "  "))))))

(defun magit-review-cli--parse-lines (spec side)
  "Parse line SPEC into (START START-SIDE END END-SIDE).
SPEC is N, A-B, or either endpoint prefixed with old: or new:, as in
old:12-new:14.  Endpoints without a prefix are on SIDE."
  (cond
   ((string-match "\\`\\([0-9]+\\):\\([0-9]+\\)\\'" spec)
    (list (string-to-number (match-string 1 spec)) side
          (string-to-number (match-string 2 spec)) side))
   ((string-match (concat "\\`\\(?:\\(old\\|new\\):\\)?\\([0-9]+\\)"
                          "\\(?:[-,]\\(?:\\(old\\|new\\):\\)?\\([0-9]+\\)\\)?\\'")
                  spec)
    (let* ((s1 (if (match-string 1 spec) (intern (match-string 1 spec)) side))
           (a (string-to-number (match-string 2 spec)))
           (s2 (cond ((match-string 3 spec) (intern (match-string 3 spec)))
                     ((match-string 4 spec) side)
                     (t s1)))
           (b (if (match-string 4 spec) (string-to-number (match-string 4 spec)) a)))
      (list a s1 b s2)))
   (t (magit-review-cli--usage-error "Bad line spec %s (want N, A-B or old:A-new:B)" spec))))

(defun magit-review-cli--cmd-comment (root positional options)
  "Create a new thread in ROOT from POSITIONAL and OPTIONS."
  (let* ((spec (or (car positional) (magit-review-cli--usage-error "Missing TARGET")))
         (target (magit-review-resolve-target root spec))
         (file (magit-review-cli--opt options "--file"))
         (side (if (magit-review-cli--opt options "--old") 'old 'new))
         (lines (cond ((magit-review-cli--opt options "--lines")
                       (magit-review-cli--parse-lines (magit-review-cli--opt options "--lines") side))
                      ((magit-review-cli--opt options "--line")
                       (magit-review-cli--parse-lines (magit-review-cli--opt options "--line") side))))
         (body (magit-review-cli--body options))
         (author (magit-review-cli--author root options))
         anchor snippet)
    (cond
     ((and lines (not file)) (magit-review-cli--usage-error "--line needs --file"))
     (lines
      (let ((res (pcase-let ((`(,a ,s1 ,b ,s2) lines))
                   (magit-review-make-line-anchor root target file a b s1 s2))))
        (setq anchor (car res) snippet (cdr res))))
     (file
      (let* ((files (magit-review-target-diff root target))
             (f (magit-review-diff-file files file)))
        (unless (or f (magit-review--blob root (plist-get target :tip) file))
          (magit-review--error "%s is not in %s" file (magit-review-cli--key-label
                                                       (magit-review-target-key target))))
        (setq anchor (list :kind "file" :path (if f (plist-get f :path) file)
                           :old_path (if f (or (plist-get f :old-path) (plist-get f :path)) file)))))
     (t (setq anchor (list :kind "commit"))))
    (let ((thread (magit-review-add-thread root target anchor body author snippet)))
      (if magit-review-cli--json
          (magit-review-cli--print-json (append (list :review (magit-review-target-key target)) thread))
        (magit-review-cli--print "Created thread %s on %s %s"
                                 (plist-get thread :id)
                                 (magit-review-cli--key-label (magit-review-target-key target))
                                 (magit-review-anchor-label anchor))))))

(defun magit-review-cli--cmd-reply (root positional options)
  "Reply to the thread in POSITIONAL in ROOT, with the body in OPTIONS."
  (let* ((id (magit-review-cli--id-arg positional "thread"))
         (comment (magit-review-add-reply root id (magit-review-cli--body options)
                                          (magit-review-cli--author root options))))
    (if magit-review-cli--json
        (magit-review-cli--print-json
         (list :thread (plist-get (nth 2 (magit-review-find-thread root id)) :id)
               :comment comment))
      (magit-review-cli--print "Added comment %s" (plist-get comment :id)))))

(defun magit-review-cli--set-status (root positional options status)
  "Set the STATUS of the thread in POSITIONAL in ROOT.
OPTIONS may hold a comment to add."
  (let* ((id (magit-review-cli--id-arg positional "thread"))
         (author (magit-review-cli--author root options))
         (body (magit-review-cli--body options t)))
    (when body (magit-review-add-reply root id body author))
    (let ((thread (magit-review-set-status root id status author)))
      (if magit-review-cli--json
          (magit-review-cli--print-json thread)
        (magit-review-cli--print "Thread %s is now %s" (plist-get thread :id) status)))))

(defun magit-review-cli--cmd-edit (root positional options)
  "Edit the comment in POSITIONAL in ROOT, with the body in OPTIONS."
  (let* ((id (magit-review-cli--id-arg positional "comment"))
         (thread (magit-review-edit-comment root id (magit-review-cli--body options))))
    (if magit-review-cli--json
        (magit-review-cli--print-json thread)
      (magit-review-cli--print "Edited comment in thread %s" (plist-get thread :id)))))

(defun magit-review-cli--cmd-delete (root positional _options)
  "Delete the thread or comment in POSITIONAL in ROOT."
  (let* ((id (magit-review-cli--id-arg positional "thread or comment"))
         (what (magit-review-delete-id root id)))
    (if magit-review-cli--json
        (magit-review-cli--print-json (list :deleted (symbol-name what) :id id))
      (magit-review-cli--print "Deleted %s %s" what id))))

(defun magit-review-cli--cmd-reanchor (root _positional options)
  "Carry threads in ROOT forward through rewritten commits.
OPTIONS give explicit rewrites, otherwise they are detected."
  (let* ((from (magit-review-cli--opt options "--from"))
         (to (magit-review-cli--opt options "--to"))
         (pairs
          (cond
           ((magit-review-cli--opt options "--stdin")
            (cl-loop for line in (split-string (magit-review-cli--read-stdin) "\n" t)
                     for fields = (split-string line)
                     when (>= (length fields) 2)
                     collect (cons (nth 0 fields) (nth 1 fields))))
           ((or from to)
            (unless (and from to) (magit-review-cli--usage-error "Need both --from and --to"))
            (list (cons (or (magit-review--rev-parse root from)
                            ;; OLD may be a dangling id given in full.
                            (and (string-match-p "\\`[0-9a-f]\\{40,64\\}\\'" from) from)
                            (magit-review--error "Unknown revision: %s" from))
                        (magit-review--rev-parse-or-error root to))))
           (t (magit-review-detect-rewrites root))))
         (results (and pairs (magit-review-apply-rewrites root pairs))))
    (if magit-review-cli--json
        (magit-review-cli--print-json-array
         (mapcar (lambda (r) (list :from (nth 0 r) :to (nth 1 r)
                                   :threads (nth 2 r) :outdated (nth 3 r)))
                 results))
      (if (null results)
          (magit-review-cli--print "Nothing to re-anchor.")
        (dolist (r results)
          (magit-review-cli--print "%s -> %s: %d thread%s carried, %d outdated"
                                   (magit-review-cli--key-label (nth 0 r))
                                   (magit-review-cli--key-label (nth 1 r))
                                   (nth 2 r) (if (= 1 (nth 2 r)) "" "s") (nth 3 r)))))))

(defun magit-review-cli--program ()
  "Return the absolute path of the launcher running this CLI.
Both bin/magit-review and launchers from `magit-review-install-cli'
export it as $MAGIT_REVIEW_BIN."
  (or (getenv "MAGIT_REVIEW_BIN")
      (magit-review--error "$MAGIT_REVIEW_BIN is unset; run the CLI through its launcher")))

(defun magit-review-cli--emacs ()
  "Return the Emacs executable to record in the hook."
  (or (getenv "MAGIT_REVIEW_EMACS")
      (executable-find "emacs")
      (expand-file-name invocation-name invocation-directory)))

(defun magit-review-cli--cmd-path (root _positional _options)
  "Print where ROOT's review store lives."
  (let ((loc (magit-review-store-location root)))
    (if magit-review-cli--json
        (magit-review-cli--print-json
         (list :path (plist-get loc :dir)
               :source (plist-get loc :source)
               :setting (plist-get loc :setting)
               :external (and (plist-get loc :external) t)
               :base (plist-get loc :base)
               :repository (directory-file-name root)
               :exists (and (file-directory-p (plist-get loc :dir)) t)))
      (magit-review-cli--print "%s" (plist-get loc :dir)))))

(defun magit-review-cli--cmd-install-hook (root _positional options)
  "Install the post-rewrite hook in ROOT, with --force in OPTIONS."
  (let ((file (magit-review-hook-install root (magit-review-cli--program)
                                         (magit-review-cli--emacs)
                                         (magit-review-cli--opt options "--force")))
        (recorded (magit-review-hook-store-setting root)))
    (magit-review-cli--print "Installed post-rewrite hook in %s" file)
    (when recorded
      (magit-review-cli--print
       "The hook uses --store-dir %s (from %s); re-run install-hook if that changes."
       recorded (plist-get (magit-review-store-location root) :source)))))

(defun magit-review-cli--cmd-uninstall-hook (root _positional _options)
  "Uninstall the post-rewrite hook from ROOT."
  (if-let* ((file (magit-review-hook-uninstall root)))
      (magit-review-cli--print "Removed magit-review from %s" file)
    (magit-review-cli--print "No magit-review hook installed.")))

(defconst magit-review-cli--commands
  `(("list" . magit-review-cli--cmd-list)
    ("ls" . magit-review-cli--cmd-list)
    ("threads" . magit-review-cli--cmd-threads)
    ("show" . magit-review-cli--cmd-show)
    ("diff" . magit-review-cli--cmd-diff)
    ("comment" . magit-review-cli--cmd-comment)
    ("reply" . magit-review-cli--cmd-reply)
    ("resolve" . ,(lambda (r p o) (magit-review-cli--set-status r p o "resolved")))
    ("reopen" . ,(lambda (r p o) (magit-review-cli--set-status r p o "open")))
    ("edit" . magit-review-cli--cmd-edit)
    ("delete" . magit-review-cli--cmd-delete)
    ("rm" . magit-review-cli--cmd-delete)
    ("reanchor" . magit-review-cli--cmd-reanchor)
    ("install-hook" . magit-review-cli--cmd-install-hook)
    ("uninstall-hook" . magit-review-cli--cmd-uninstall-hook)
    ("path" . magit-review-cli--cmd-path))
  "CLI commands.")

(defun magit-review-cli-run (args)
  "Run the CLI with ARGS (a list of strings)."
  (pcase-let* ((`(,positional . ,options) (magit-review-cli--parse args))
               (command (pop positional))
               (magit-review-cli--json (magit-review-cli--opt options "--json"))
               (magit-review-cli--quiet (magit-review-cli--opt options "--quiet" "-q"))
               (magit-review-store-override (magit-review-cli--opt options "--store-dir"))
               (default-directory (file-name-as-directory
                                   (expand-file-name (or (magit-review-cli--opt options "-C")
                                                         default-directory)))))
    (cond
     ((or (null command) (member command '("help" "-h" "--help"))
          (magit-review-cli--opt options "-h" "--help"))
      (let ((magit-review-cli--quiet nil))
        (magit-review-cli--print "%s" (string-trim-right magit-review-cli--usage))))
     (t
      (let ((fn (or (cdr (assoc command magit-review-cli--commands))
                    (magit-review-cli--usage-error "Unknown command %s" command)))
            (root (or (magit-review-toplevel default-directory)
                      (magit-review--error "Not inside a git repository: %s"
                                           default-directory))))
        (funcall fn root positional options))))))

(defun magit-review-cli-main ()
  "Entry point for `emacs --batch -f magit-review-cli-main -- ARGS'."
  (let ((args command-line-args-left))
    (setq command-line-args-left nil)
    (when (equal (car args) "--") (pop args))
    (setq locale-coding-system 'utf-8)
    (prefer-coding-system 'utf-8)
    (kill-emacs
     (condition-case err
         (progn (magit-review-cli-run args) 0)
       (magit-review-cli-usage
        (message "magit-review: %s\nRun \"magit-review help\" for usage." (cadr err))
        2)
       (magit-review-error
        (message "magit-review: %s" (cadr err))
        1)
       (error
        (message "magit-review: %s" (error-message-string err))
        1)))))

(provide 'magit-review-cli)
;;; magit-review-cli.el ends here
