;;; magit-review-core.el --- Storage and anchoring for magit-review -*- lexical-binding: t; -*-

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

;; UI-independent core shared by the Magit front-end (`magit-review')
;; and the agent CLI (`magit-review-cli').
;; It depends only on Emacs and git, never on Magit, so the CLI starts
;; fast in `emacs --batch'.
;;
;; Responsibilities:
;;
;; - Per-repo store under <toplevel>/.review/ (hidden through
;;   .git/info/exclude), one pretty-printed JSON file per review target.
;; - Cross-process safety: every mutation is a read-modify-write under
;;   an atomic mkdir lock, and files are replaced via rename(2) so
;;   readers never observe partial writes.
;; - Parsing git diffs into numbered lines, building anchors.
;; - Re-anchoring threads when commits are rewritten (amend/rebase):
;;   anchors are shifted through `git diff -U0' of the old and new blob,
;;   and threads become outdated only if their own lines changed.
;;
;; Data model (see CONTRIBUTING.md for the full schema): objects are plists
;; with keyword keys, JSON arrays are lists.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'iso8601)

(defgroup magit-review nil
  "Local, persistent, per-commit code review for Magit."
  :group 'tools
  :prefix "magit-review-")

(defconst magit-review-format-version 1
  "Version of the on-disk JSON format.")

(defconst magit-review-directory-name ".review"
  "Name of the per-repository review store, relative to the toplevel.")

(defcustom magit-review-git-executable "git"
  "The git executable used by magit-review."
  :type 'string)

(defcustom magit-review-lock-timeout 10
  "Seconds to wait for the store lock before giving up."
  :type 'number)

(defcustom magit-review-lock-stale-seconds 60
  "Age in seconds after which a leftover store lock is considered stale."
  :type 'number)

(define-error 'magit-review-error "magit-review")

(defun magit-review--error (fmt &rest args)
  "Signal a `magit-review-error' with message FMT formatted with ARGS."
  (signal 'magit-review-error (list (apply #'format-message fmt args))))

;;;; Git

(defun magit-review--git-run (root args &optional input)
  "Run git with ARGS in ROOT, feeding INPUT on stdin if non-nil.
Return (EXIT-CODE STDOUT STDERR)."
  (let ((default-directory (file-name-as-directory (expand-file-name root)))
        (errfile (make-temp-file "magit-review-err"))
        (process-environment (append '("GIT_OPTIONAL_LOCKS=0" "LC_ALL=C"
                                       "GIT_TERMINAL_PROMPT=0")
                                     process-environment)))
    (unwind-protect
        (with-temp-buffer
          (set-buffer-multibyte t)
          (let* ((coding-system-for-read 'utf-8-unix)
                 (coding-system-for-write 'utf-8-unix)
                 (all (append (list "--no-pager" "-c" "core.quotePath=false"
                                    "-c" "color.ui=false")
                              args))
                 (exit (if input
                           (progn
                             (insert input)
                             (apply #'call-process-region (point-min) (point-max)
                                    magit-review-git-executable t
                                    (list t errfile) nil all))
                         (apply #'call-process magit-review-git-executable nil
                                (list t errfile) nil all))))
            ;; With DELETE=t, `call-process-region' replaced the input.
            (list exit
                  (buffer-string)
                  (with-temp-buffer
                    (insert-file-contents errfile)
                    (string-trim (buffer-string))))))
      (delete-file errfile))))

(defun magit-review--git (root &rest args)
  "Run git with ARGS in ROOT and return stdout.  Signal on failure."
  (pcase-let ((`(,exit ,out ,err) (magit-review--git-run root args)))
    (unless (eq exit 0)
      (magit-review--error "Running git %s failed: %s"
                           (string-join args " ")
                           (if (string-empty-p err) out err)))
    out))

(defun magit-review--git-string (root &rest args)
  "Run git with ARGS in ROOT; return trimmed stdout or nil on failure."
  (pcase-let ((`(,exit ,out ,_err) (magit-review--git-run root args)))
    (and (eq exit 0)
         (let ((s (string-trim-right out)))
           (and (not (string-empty-p s)) s)))))

(defun magit-review--git-lines (root &rest args)
  "Run git with ARGS in ROOT and return stdout as a list of lines."
  (split-string (apply #'magit-review--git root args) "\n" t))

(defun magit-review-toplevel (&optional directory)
  "Return the toplevel of the git worktree containing DIRECTORY, or nil."
  (let ((dir (expand-file-name (or directory default-directory))))
    (when (file-directory-p dir)
      (when-let* ((top (magit-review--git-string dir "rev-parse" "--show-toplevel")))
        (file-name-as-directory top)))))

(defun magit-review--rev-parse (root rev)
  "Return the full commit id of REV in ROOT, or nil."
  (magit-review--git-string root "rev-parse" "--verify" "--quiet"
                            "--end-of-options" (concat rev "^{commit}")))

(defun magit-review--rev-parse-or-error (root rev)
  "Return the full commit id of REV in ROOT or signal an error."
  (or (magit-review--rev-parse root rev)
      (magit-review--error "Unknown revision: %s" rev)))

(defun magit-review--parents (root commit)
  "Return the list of parent ids of COMMIT in ROOT."
  (cdr (split-string (magit-review--git root "rev-list" "--parents" "-n1"
                                        commit)
                     "[ \n]" t)))

(defun magit-review--commit-subject (root commit)
  "Return the subject line of COMMIT in ROOT."
  (or (magit-review--git-string root "show" "-s" "--format=%s" commit) ""))

(defun magit-review--empty-tree (root)
  "Return the id of the empty tree in ROOT's object format."
  (magit-review--git-string root "hash-object" "-t" "tree" "/dev/null"))

(defun magit-review--blob (root rev path)
  "Return the blob id of PATH at REV in ROOT, or nil if absent."
  (and rev path
       (magit-review--git-string root "rev-parse" "--verify" "--quiet"
                                 (format "%s:%s" rev path))))

(defun magit-review--file-lines (root rev path)
  "Return the lines of PATH at REV in ROOT as a vector, or nil."
  (when-let* ((blob (magit-review--blob root rev path)))
    (pcase-let ((`(,exit ,out ,_) (magit-review--git-run root (list "cat-file" "blob" blob))))
      (when (eq exit 0)
        (vconcat (split-string (string-remove-suffix "\n" out) "\n"))))))

;;;; Store location

(defcustom magit-review-store-directory nil
  "Where Emacs keeps review stores when nothing more specific is set.
nil defers to git config `magit-review.dir' and then to the default,
`in-repo' (a `.review/' directory in each worktree).  A directory
\(absolute or ~/) is a base under which each repository gets its own
subdirectory.

The CLI and git hooks cannot read this option, so prefer the git config
key, which every tool sees.  Emacs passes this value to the processes
it starts (including git hooks run by Magit) as $MAGIT_REVIEW_DEFAULT_DIR.
Precedence, highest first: the CLI's --store-dir, $MAGIT_REVIEW_DIR,
git config magit-review.dir, this option, $MAGIT_REVIEW_DEFAULT_DIR."
  :type '(choice (const :tag "Default (git config, else in-repo)" nil)
                 (const :tag "Inside each worktree (.review/)" in-repo)
                 (directory :tag "Base directory for external stores")))

(defvar magit-review-store-override nil
  "Store location overriding all configuration (the CLI's --store-dir).")

(defvar magit-review--store-cache (make-hash-table :test #'equal)
  "Resolved store locations by repository toplevel.")

(defun magit-review-clear-store-cache (&optional root)
  "Forget resolved store locations, for ROOT or all repositories."
  (if root
      (remhash (file-name-as-directory (expand-file-name root)) magit-review--store-cache)
    (clrhash magit-review--store-cache)))

(defun magit-review--nonempty-env (name)
  "Return environment variable NAME unless unset or empty."
  (let ((v (getenv name)))
    (and v (not (string-empty-p (string-trim v))) (string-trim v))))

(defun magit-review--store-setting (root)
  "Return (VALUE . SOURCE) of the configured store location for ROOT."
  (let (v)
    (cond
     (magit-review-store-override (cons magit-review-store-override "--store-dir"))
     ((setq v (magit-review--nonempty-env "MAGIT_REVIEW_DIR")) (cons v "$MAGIT_REVIEW_DIR"))
     ((setq v (magit-review--git-string root "config" "--get" "--type=path" "magit-review.dir"))
      (cons v "git config magit-review.dir"))
     ((setq v magit-review-store-directory) (cons v "magit-review-store-directory"))
     ((setq v (magit-review--nonempty-env "MAGIT_REVIEW_DEFAULT_DIR"))
      (cons v "$MAGIT_REVIEW_DEFAULT_DIR"))
     (t (cons 'in-repo "default")))))

(defun magit-review--in-repo-setting-p (value)
  "Return non-nil if VALUE selects the in-repo store."
  (or (eq value 'in-repo)
      (and (stringp value) (string-equal-ignore-case (string-trim value) "in-repo"))))

(defun magit-review--repo-identity (root)
  "Return (NAME . GIT-DIR) identifying ROOT's repository.
GIT-DIR is the true name of the common git directory, shared by all
linked worktrees; NAME is a readable name derived from it."
  (let* ((common (or (magit-review--git-string root "rev-parse" "--path-format=absolute"
                                               "--git-common-dir")
                     (magit-review--error "Cannot find the git directory of %s" root)))
         (git-dir (directory-file-name (file-truename (expand-file-name common root))))
         (base (file-name-nondirectory git-dir))
         (name (if (equal base ".git")
                   (file-name-nondirectory (directory-file-name (file-name-directory git-dir)))
                 (string-remove-suffix ".git" base))))
    (cons (replace-regexp-in-string "[^[:alnum:]._-]+" "_" (if (string-empty-p name) "repo" name))
          git-dir)))

(defun magit-review-store-location (root)
  "Return where ROOT's review store lives, as a plist.
Keys: :dir (the store directory), :source (which setting decided it),
:setting (its value), :external (non-nil outside the worktree), :base
\(the base directory for external stores) and :git-dir."
  (let ((key (file-name-as-directory (expand-file-name root))))
    (or (and (not magit-review-store-override) (gethash key magit-review--store-cache))
        (let* ((setting (magit-review--store-setting key))
               (value (car setting))
               (loc
                (if (magit-review--in-repo-setting-p value)
                    (list :dir (file-name-as-directory
                                (expand-file-name magit-review-directory-name key))
                          :source (cdr setting) :setting "in-repo" :external nil)
                  (let ((base (expand-file-name (substitute-in-file-name value))))
                    (unless (file-name-absolute-p (substitute-in-file-name value))
                      (magit-review--error
                       "Store location %S from %s must be `in-repo' or an absolute or ~/ path"
                       value (cdr setting)))
                    (pcase-let ((`(,name . ,git-dir) (magit-review--repo-identity key)))
                      (let ((dir (file-name-as-directory
                                  (expand-file-name
                                   (format "%s-%s" name (substring (secure-hash 'sha1 git-dir) 0 10))
                                   base))))
                        (list :dir dir :source (cdr setting) :setting value
                              :external (not (file-in-directory-p (file-truename dir)
                                                                  (file-truename key)))
                              :base (file-name-as-directory base) :git-dir git-dir)))))))
          (unless magit-review-store-override
            (puthash key loc magit-review--store-cache))
          loc))))

(defun magit-review-store-dir (root)
  "Return the review store directory for ROOT."
  (plist-get (magit-review-store-location root) :dir))

;;;; Store

(defun magit-review--key-file (root key)
  "Return the JSON file for review KEY in ROOT."
  (expand-file-name (concat key ".json") (magit-review-store-dir root)))

(defun magit-review--store-readme (root)
  "Return the README written into ROOT's review store."
  (let ((loc (magit-review-store-location root)))
    (concat
     "# magit-review store\n\n"
     "This directory holds local code review threads created by magit-review\n"
     "(Emacs/Magit) and by agents through the `magit-review` CLI.\n\n"
     (if (plist-get loc :external)
         (format "Repository: %s\nGit directory: %s\n\n"
                 (directory-file-name root) (plist-get loc :git-dir))
       "It is hidden from git via .git/info/exclude and is never committed.\n\n")
     "- `<commit-sha>.json`        threads on a single commit
- `<base-sha>..<tip-sha>.json` threads on a commit range
- `.lock/`                   transient lock directory held during writes

Prefer the CLI for writes; it locks the store, writes atomically and
keeps the format valid:

    magit-review threads --status open      # what needs attention
    magit-review show <thread-id>           # thread + diff context
    magit-review reply <thread-id> --author <you> -m \"...\"
    magit-review resolve <thread-id> --author <you>
    magit-review diff HEAD                  # numbered diff with threads

Reading the JSON files directly is always safe.  If you must write them
directly, write a temp file in this directory and rename it over the
original while holding the `.lock/` directory (mkdir to acquire,
rmdir to release).
")))

(defun magit-review--info-exclude-file (root)
  "Return the info/exclude file used by ROOT."
  (expand-file-name
   (magit-review--git-string root "rev-parse" "--git-path" "info/exclude")
   root))

(defun magit-review--ensure-excluded (root dir)
  "List store DIR in ROOT's info/exclude if it is inside the worktree."
  ;; Compare true names: the worktree or the configured path may go
  ;; through symlinks (e.g. /var -> /private/var on macOS).
  (let ((true-root (file-name-as-directory (file-truename root)))
        (true-dir (file-name-as-directory (file-truename dir))))
    (when (file-in-directory-p true-dir true-root)
      (let ((file (magit-review--info-exclude-file root))
            (pattern (concat "/" (file-relative-name (directory-file-name true-dir) true-root)
                             "/")))
        (unless (and (file-exists-p file)
                     (with-temp-buffer
                       (insert-file-contents file)
                       (re-search-forward
                        (concat "^" (regexp-quote pattern) "[ \t]*$") nil t)))
          (make-directory (file-name-directory file) t)
          (with-temp-buffer
            (when (file-exists-p file)
              (insert-file-contents file)
              (goto-char (point-max))
              (unless (or (bobp) (eq (char-before) ?\n))
                (insert "\n")))
            (insert "# magit-review local review threads\n" pattern "\n")
            (let ((coding-system-for-write 'utf-8-unix))
              (write-region (point-min) (point-max) file nil 'silent))))))))

(defun magit-review-ensure-store (root)
  "Create the review store for ROOT if needed and return its directory.
Only a store inside the worktree is added to .git/info/exclude."
  (let ((dir (magit-review-store-dir root)))
    (unless (file-directory-p dir)
      (make-directory dir t))
    (magit-review--ensure-excluded root dir)
    (let ((readme (expand-file-name "README.md" dir)))
      (unless (file-exists-p readme)
        (magit-review--write-file-atomic readme (magit-review--store-readme root))))
    dir))

(defvar magit-review--locks-held nil
  "Store directories whose lock is held by this process.")

(defun magit-review--file-age (file)
  "Return the age of FILE in seconds, or nil if it does not exist."
  (when-let* ((attrs (file-attributes file)))
    (float-time (time-subtract nil (file-attribute-modification-time attrs)))))

(defun magit-review--lock-owner (lock)
  "Return the owner token recorded in LOCK, or nil."
  (ignore-errors
    (with-temp-buffer
      (insert-file-contents (expand-file-name "owner" lock))
      (string-trim (buffer-string)))))

(defun magit-review--owner-dead-p (owner)
  "Return non-nil if the OWNER token names a dead process on this host."
  (when (and owner (string-match "\\`\\(.*\\) \\([0-9]+\\) [0-9a-f]+\\'" owner))
    (let ((host (match-string 1 owner))
          (pid (string-to-number (match-string 2 owner))))
      (and (equal host (system-name))
           ;; Only trust the check where process inspection works.
           (process-attributes (emacs-pid))
           (not (process-attributes pid))))))

(defun magit-review--lock-stale-p (lock owner)
  "Return non-nil if LOCK, owned by OWNER, is abandoned."
  (or (> (or (magit-review--file-age lock) 0) magit-review-lock-stale-seconds)
      (magit-review--owner-dead-p owner)))

(defun magit-review--break-stale-lock (lock owner)
  "Remove LOCK if it still belongs to OWNER and is abandoned.
Breakers serialize on a second lock and re-check the owner token right
before removing, so a lock that was released and re-acquired since
OWNER was read (OWNER's process may have exited normally) is never
removed."
  (let ((mutex (concat lock ".break")))
    ;; A breaker holds this only for a few milliseconds.
    (when (> (or (magit-review--file-age mutex) 0) 10)
      (ignore-errors (delete-directory mutex t)))
    (when (ignore-errors (make-directory mutex) t)
      (unwind-protect
          (when (and (file-directory-p lock)
                     (equal (magit-review--lock-owner lock) owner)
                     (magit-review--lock-stale-p lock owner))
            (delete-directory lock t))
        (ignore-errors (delete-directory mutex t))))))

(defun magit-review--call-with-lock (root fn)
  "Call FN while holding the store lock of ROOT.
The lock is a directory created with mkdir(2), which is atomic, so it
also excludes other processes (agents, git hooks) using the CLI.  It
records its owner, so locks of crashed processes are broken at once,
and a holder only ever removes its own lock."
  (let* ((dir (magit-review-ensure-store root))
         (lock (expand-file-name ".lock" dir)))
    (if (member dir magit-review--locks-held)
        (funcall fn)
      (let ((deadline (+ (float-time) magit-review-lock-timeout))
            (token (format "%s %d %s" (system-name) (emacs-pid) (magit-review--random-id)))
            acquired)
        (while (not acquired)
          (condition-case nil
              (progn (make-directory lock)
                     (setq acquired t)
                     (write-region token nil (expand-file-name "owner" lock) nil 'silent))
            (file-already-exists
             (let ((age (magit-review--file-age lock))
                   (owner (magit-review--lock-owner lock)))
               (cond
                ((and age (magit-review--lock-stale-p lock owner))
                 (magit-review--break-stale-lock lock owner)
                 (sleep-for 0.01))
                ((> (float-time) deadline)
                 (magit-review--error
                  "Review store is locked by %s (remove %s if stale)"
                  (or owner "another process") lock))
                (t (sleep-for 0.02)))))))
        (unwind-protect
            (let ((magit-review--locks-held (cons dir magit-review--locks-held)))
              (funcall fn))
          (when (equal (magit-review--lock-owner lock) token)
            (ignore-errors (delete-directory lock t))))))))

(defmacro magit-review-with-lock (root &rest body)
  "Evaluate BODY while holding the review store lock of ROOT."
  (declare (indent 1) (debug t))
  `(magit-review--call-with-lock ,root (lambda () ,@body)))

(defun magit-review--write-file-atomic (file string)
  "Atomically replace FILE with STRING (UTF-8)."
  (let ((tmp (make-temp-file (expand-file-name ".tmp-" (file-name-directory file)))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix)
                (write-region-inhibit-fsync nil))
            (write-region string nil tmp nil 'silent))
          (set-file-modes tmp #o644)
          (rename-file tmp file t)
          (setq tmp nil))
      (when tmp (ignore-errors (delete-file tmp))))))

;;;; JSON

(defconst magit-review--array-keys
  '(:threads :comments :history :snippet :hunks :lines :files :context
             :commits :stat)
  "Keys whose values are JSON arrays, even when empty.")

(defconst magit-review--boolean-keys '(:outdated :binary :truncated :anchored :external :exists)
  "Keys whose values are JSON booleans.")

(defun magit-review--plist-p (value)
  "Return non-nil if VALUE looks like a plist object."
  (and (consp value) (keywordp (car value))))

(defun magit-review--valid-text (string)
  "Return STRING with raw bytes (invalid UTF-8) replaced by U+FFFD."
  (let ((s (if (multibyte-string-p string) string (decode-coding-string string 'utf-8))))
    (if (seq-some (lambda (c) (>= c #x3fff80)) s)
        (apply #'string (mapcar (lambda (c) (if (>= c #x3fff80) #xfffd c)) s))
      s)))

(defun magit-review--json-string (string)
  "Encode STRING as a JSON string literal (a multibyte string)."
  ;; `json-serialize' returns unibyte UTF-8.
  (decode-coding-string (json-serialize (magit-review--valid-text string)) 'utf-8))

(defun magit-review--json-scalar (value)
  "Encode scalar VALUE as JSON text."
  (cond ((eq value t) "true")
        ((eq value :false) "false")
        ((null value) "null")
        ((stringp value) (magit-review--json-string value))
        ((integerp value) (number-to-string value))
        ((numberp value) (number-to-string value))
        ((symbolp value) (magit-review--json-string (symbol-name value)))
        (t (error "Cannot encode %S as JSON" value))))

(defun magit-review--json-inline-p (value)
  "Return non-nil if VALUE is a small object or array of scalars."
  (and (consp value)
       (let ((vals (if (magit-review--plist-p value)
                       (cl-loop for (_k v) on value by #'cddr collect v)
                     value)))
         (and (<= (length vals) 4)
              (cl-every (lambda (v) (not (consp v))) vals)
              (cl-every (lambda (v) (not (and (stringp v) (> (length v) 30)))) vals)))))

(defun magit-review--json-insert (value &optional indent key)
  "Insert VALUE as pretty-printed JSON at INDENT.
KEY is the object key VALUE belongs to, used to pick array/boolean
encodings for nil."
  (let ((indent (or indent 0)))
    (cond
     ((and (null value) (memq key magit-review--array-keys)) (insert "[]"))
     ((and (null value) (memq key magit-review--boolean-keys)) (insert "false"))
     ((magit-review--plist-p value)
      (if (magit-review--json-inline-p value)
          (progn
            (insert "{")
            (cl-loop for (k v) on value by #'cddr
                     for first = t then nil
                     do (unless first (insert ", "))
                     (insert (magit-review--json-string (substring (symbol-name k) 1)) ": ")
                     (magit-review--json-insert v 0 k))
            (insert "}"))
        (insert "{")
        (cl-loop for (k v) on value by #'cddr
                 for first = t then nil
                 do (insert (if first "\n" ",\n") (make-string (+ indent 2) ?\s)
                            (magit-review--json-string (substring (symbol-name k) 1)) ": ")
                 (magit-review--json-insert v (+ indent 2) k))
        (insert "\n" (make-string indent ?\s) "}")))
     ((consp value)
      (insert "[")
      (cl-loop for v in value
               for first = t then nil
               do (insert (if first "\n" ",\n") (make-string (+ indent 2) ?\s))
               (magit-review--json-insert v (+ indent 2)))
      (insert "\n" (make-string indent ?\s) "]"))
     (t (insert (magit-review--json-scalar value))))))

(defun magit-review-json-encode (value)
  "Return VALUE encoded as pretty-printed JSON text with a final newline."
  (with-temp-buffer
    (magit-review--json-insert value 0)
    (insert "\n")
    (buffer-string)))

(defun magit-review-json-decode (string)
  "Decode JSON STRING into plists and lists."
  (json-parse-string string :object-type 'plist :array-type 'list
                     :null-object nil :false-object nil))

;;;; Reviews

(defun magit-review-format-age (iso)
  "Return a short relative description of the ISO 8601 timestamp ISO."
  (if (not (stringp iso))
      ""
    (let* ((time (condition-case nil (encode-time (iso8601-parse iso))
                   (error nil)))
           (secs (and time (float-time (time-subtract nil time)))))
      (cond ((null secs) iso)
            ((< secs 60) "just now")
            ((< secs 3600) (format "%dm ago" (/ secs 60)))
            ((< secs 86400) (format "%dh ago" (/ secs 3600)))
            ((< secs (* 14 86400)) (format "%dd ago" (/ secs 86400)))
            (t (format-time-string "%Y-%m-%d" time))))))

(defun magit-review--now ()
  "Return the current UTC time as an ISO 8601 string."
  (format-time-string "%FT%TZ" nil t))

(defun magit-review--random-id ()
  "Return a random 8 hex digit identifier."
  (format "%04x%04x" (random 65536) (random 65536)))

(defun magit-review-list-keys (root)
  "Return the review keys present in ROOT's store."
  (let ((dir (magit-review-store-dir root)))
    (when (file-directory-p dir)
      (mapcar #'file-name-sans-extension
              (directory-files dir nil "\\`[0-9a-f][0-9a-f.]*\\.json\\'")))))

(defun magit-review-read (root key)
  "Return the review stored under KEY in ROOT, or nil."
  (let ((file (magit-review--key-file root key)))
    (with-temp-buffer
      (when (condition-case nil
                (let ((coding-system-for-read 'utf-8-unix))
                  (insert-file-contents file)
                  t)
              ;; Absent, or deleted by another writer since we looked.
              (file-missing nil))
        (condition-case err
            (magit-review-json-decode (buffer-string))
          (error (magit-review--error "Corrupt review file %s: %s"
                                      file (error-message-string err))))))))

(defun magit-review--write (root key review)
  "Write REVIEW under KEY in ROOT, deleting the file if it has no threads.
Must be called with the store lock held."
  (let ((file (magit-review--key-file root key)))
    (if (plist-get review :threads)
        (magit-review--write-file-atomic file (magit-review-json-encode review))
      (when (file-exists-p file) (delete-file file)))))

(defun magit-review-update (root key fn &optional target)
  "Atomically update review KEY in ROOT by calling FN on it.
FN receives the review plist (a fresh one built from TARGET when none
exists) and returns the new review.  Return FN's value."
  (magit-review-with-lock root
    (let* ((review (or (magit-review-read root key)
                       (if target
                           (list :version magit-review-format-version
                                 :target target
                                 :threads nil)
                         (magit-review--error "No review for %s" key))))
           (new (funcall fn review)))
      (setq new (plist-put new :updated_at (magit-review--now)))
      (magit-review--write root key new)
      new)))

;;;; Targets

(defun magit-review-target-key (target)
  "Return the store key of TARGET."
  (if (equal (plist-get target :type) "range")
      (concat (plist-get target :base) ".." (plist-get target :tip))
    (plist-get target :tip)))

(defun magit-review-commit-target (root commit)
  "Return the target plist for COMMIT in ROOT."
  (let ((tip (magit-review--rev-parse-or-error root commit)))
    (list :type "commit"
          :tip tip
          :base (car (magit-review--parents root tip))
          :subject (magit-review--commit-subject root tip))))

(defun magit-review-range-target (root base tip)
  "Return the target for the diff BASE..TIP in ROOT.
A range whose BASE is the first parent of TIP is a commit target."
  (let ((base (magit-review--rev-parse-or-error root base))
        (tip (magit-review--rev-parse-or-error root tip)))
    (if (equal base (car (magit-review--parents root tip)))
        (magit-review-commit-target root tip)
      (list :type "range" :base base :tip tip
            :subject (format "%s..%s" (substring base 0 7)
                             (magit-review--commit-subject root tip))))))

(defun magit-review-resolve-target (root spec)
  "Resolve SPEC (\"REV\", \"A..B\", \"A...B\" or \"REV^-\") in ROOT to a target."
  (cond
   ((string-match "\\`\\(.*?\\)\\.\\.\\.\\(.*\\)\\'" spec)
    (let* ((a (if (string-empty-p (match-string 1 spec)) "HEAD" (match-string 1 spec)))
           (b (if (string-empty-p (match-string 2 spec)) "HEAD" (match-string 2 spec)))
           (mb (or (magit-review--git-string root "merge-base" a b)
                   (magit-review--error "No merge base for %s" spec))))
      (magit-review-range-target root mb b)))
   ((string-match "\\`\\(.*?\\)\\.\\.\\(.*\\)\\'" spec)
    (let ((a (if (string-empty-p (match-string 1 spec)) "HEAD" (match-string 1 spec)))
          (b (if (string-empty-p (match-string 2 spec)) "HEAD" (match-string 2 spec))))
      (magit-review-range-target root a b)))
   ((string-match "\\`\\(.+\\)\\^-\\'" spec)
    (magit-review-commit-target root (match-string 1 spec)))
   (t (magit-review-commit-target root spec))))

(defun magit-review-target-from-key (root key)
  "Return a target for review KEY in ROOT without consulting the file."
  (if (string-match "\\`\\([0-9a-f]+\\)\\.\\.\\([0-9a-f]+\\)\\'" key)
      (magit-review-range-target root (match-string 1 key) (match-string 2 key))
    (magit-review-commit-target root key)))

;;;; Diff parsing

(defun magit-review--unquote-path (path)
  "Decode a possibly C-quoted git PATH."
  (if (string-prefix-p "\"" path)
      (decode-coding-string (string-to-unibyte
                             (encode-coding-string (read path) 'utf-8))
                            'utf-8)
    path))

(defun magit-review--strip-path (s)
  "Return path from a ---/+++ header value S, or nil for /dev/null."
  (let ((s (string-remove-suffix "\t" s)))
    (unless (equal s "/dev/null")
      (magit-review--unquote-path s))))

(defun magit-review-parse-diff (text)
  "Parse unified diff TEXT produced with --no-prefix.
Return a list of file plists (:path :old-path :status :binary :hunks).
Each hunk is (:old-start :old-count :new-start :new-count :header
:lines), each line (:kind CHAR :text :old N :new N)."
  (let (files file hunk old new)
    (cl-flet ((finish-hunk ()
                (when hunk
                  (setq hunk (plist-put hunk :lines (nreverse (plist-get hunk :lines))))
                  (setq file (plist-put file :hunks (cons hunk (plist-get file :hunks))))
                  (setq hunk nil)))
              (finish-file ()
                (when file
                  (setq file (plist-put file :hunks (nreverse (plist-get file :hunks))))
                  (push file files)
                  (setq file nil))))
      (dolist (line (split-string text "\n"))
        (cond
         ((string-prefix-p "diff --git " line)
          (finish-hunk) (finish-file)
          (setq file (list :path nil :old-path nil :status "modified"
                           :binary nil :hunks nil))
          ;; Fallback names for mode-only or binary changes.
          (let* ((rest (substring line 11))
                 (half (/ (1- (length rest)) 2))
                 (same (and (cl-oddp (length rest))
                            (eq (aref rest half) ?\s)
                            (equal (substring rest 0 half) (substring rest (1+ half))))))
            (cond
             ;; Unchanged path, possibly containing spaces: split in the middle.
             (same
              (let ((p (magit-review--unquote-path (substring rest 0 half))))
                (setq file (plist-put file :old-path p))
                (setq file (plist-put file :path p))))
             ((string-match "\\`\\(.+\\) \\(.+\\)\\'" rest)
              (setq file (plist-put file :old-path (magit-review--unquote-path (match-string 1 rest))))
              (setq file (plist-put file :path (magit-review--unquote-path (match-string 2 rest))))))))
         ((null file))
         ((and (null hunk) (string-prefix-p "--- " line))
          (let ((p (magit-review--strip-path (substring line 4))))
            (setq file (plist-put file :old-path p))
            (unless p (setq file (plist-put file :status "added")))))
         ((and (null hunk) (string-prefix-p "+++ " line))
          (let ((p (magit-review--strip-path (substring line 4))))
            (if p
                (setq file (plist-put file :path p))
              (setq file (plist-put file :status "deleted"))
              (setq file (plist-put file :path (plist-get file :old-path))))))
         ((and (null hunk) (string-prefix-p "rename from " line))
          (setq file (plist-put file :status "renamed"))
          (setq file (plist-put file :old-path (magit-review--unquote-path (substring line 12)))))
         ((and (null hunk) (string-prefix-p "rename to " line))
          (setq file (plist-put file :path (magit-review--unquote-path (substring line 10)))))
         ((and (null hunk) (string-prefix-p "new file mode" line))
          (setq file (plist-put file :status "added")))
         ((and (null hunk) (string-prefix-p "deleted file mode" line))
          (setq file (plist-put file :status "deleted")))
         ((and (null hunk) (string-prefix-p "Binary files" line))
          (setq file (plist-put file :binary t)))
         ((string-match "\\`@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@" line)
          (finish-hunk)
          (let ((os (string-to-number (match-string 1 line)))
                (oc (if (match-string 2 line) (string-to-number (match-string 2 line)) 1))
                (ns (string-to-number (match-string 3 line)))
                (nc (if (match-string 4 line) (string-to-number (match-string 4 line)) 1)))
            (setq hunk (list :old-start os :old-count oc :new-start ns :new-count nc
                             :header line :lines nil)
                  old os new ns)))
         ((null hunk))
         ((string-empty-p line))
         (t
          (let ((kind (aref line 0)) (text (substring line 1)))
            (pcase kind
              (?+ (push (list :kind ?+ :text text :old nil :new new) (plist-get hunk :lines))
                  (cl-incf new))
              (?- (push (list :kind ?- :text text :old old :new nil) (plist-get hunk :lines))
                  (cl-incf old))
              (?\s (push (list :kind ?\s :text text :old old :new new) (plist-get hunk :lines))
                   (cl-incf old) (cl-incf new))
              (_ nil))))))
      (finish-hunk)
      (finish-file))
    (nreverse files)))

(defun magit-review-target-diff (root target &optional context)
  "Return the parsed diff of TARGET in ROOT with CONTEXT lines."
  (let ((base (or (plist-get target :base) (magit-review--empty-tree root))))
    (magit-review-parse-diff
     (magit-review--git root "diff" "--no-color" "--no-ext-diff" "--no-prefix"
                        "-M" (format "-U%d" (or context 3))
                        base (plist-get target :tip) "--"))))

(defun magit-review-diff-file (files path)
  "Return the file plist for PATH (new or old name) in parsed FILES."
  (or (cl-find path files :key (lambda (f) (plist-get f :path)) :test #'equal)
      (cl-find path files :key (lambda (f) (plist-get f :old-path)) :test #'equal)))

(defun magit-review-diff-file-lines (file)
  "Return all diff lines of parsed FILE in order."
  (cl-loop for h in (plist-get file :hunks) append (plist-get h :lines)))

;;;; Anchors

(defun magit-review--range (lo hi)
  "Return a range plist for LO..HI, or nil if LO is nil."
  (and lo (list :start lo :end (or hi lo))))

(defun magit-review-anchor-from-lines (path old-path lines)
  "Build a line anchor on PATH/OLD-PATH covering diff LINES.
LINES is a contiguous run of parsed diff line plists."
  (let ((olds (delq nil (mapcar (lambda (l) (plist-get l :old)) lines)))
        (news (delq nil (mapcar (lambda (l) (plist-get l :new)) lines))))
    (list :kind "line" :path path :old_path (or old-path path)
          :old (and olds (magit-review--range (apply #'min olds) (apply #'max olds)))
          :new (and news (magit-review--range (apply #'min news) (apply #'max news))))))

(defun magit-review-line-in-anchor-p (anchor kind old new)
  "Return non-nil if a diff line of KIND with numbers OLD/NEW is in ANCHOR."
  (let ((o (plist-get anchor :old)) (n (plist-get anchor :new)))
    (cl-flet ((in (r x) (and r x (<= (plist-get r :start) x (plist-get r :end)))))
      (pcase kind
        (?+ (in n new))
        (?- (in o old))
        (_ (or (in n new) (in o old)))))))

(defun magit-review-snippet (lines)
  "Return a snippet (list of prefixed strings) for diff LINES."
  (let ((lines (if (> (length lines) 30)
                   (append (seq-take lines 15) (last lines 14))
                 lines)))
    (mapcar (lambda (l) (concat (string (plist-get l :kind)) (plist-get l :text)))
            lines)))

(defun magit-review--anchor-lines-in-diff (files anchor)
  "Return the parsed diff lines of FILES inside line ANCHOR."
  (when-let* ((file (magit-review-diff-file files (plist-get anchor :path))))
    (cl-remove-if-not
     (lambda (l) (magit-review-line-in-anchor-p
                  anchor (plist-get l :kind) (plist-get l :old) (plist-get l :new)))
     (magit-review-diff-file-lines file))))

(defun magit-review-make-line-anchor (root target path start &optional end side end-side)
  "Build a line anchor in ROOT's TARGET for PATH lines START..END.
START is on SIDE, END on END-SIDE (default SIDE); each is `new'
\(default, the tip) or `old' (the base).  The anchor covers the
contiguous run of diff lines from START to END, so a region spanning
removed and added lines anchors both sides; with different sides, e.g.
from a removed line to an added one, both lines must be in the diff.
Lines outside the diff are anchored on SIDE only.  Return
\(ANCHOR . SNIPPET)."
  (let* ((end (or end start))
         (side (or side 'new))
         (end-side (or end-side side))
         (key (if (eq side 'old) :old :new))
         (end-key (if (eq end-side 'old) :old :new))
         (files (magit-review-target-diff root target))
         (file (magit-review-diff-file files path))
         (lines (and file (magit-review-diff-file-lines file)))
         (first (cl-position-if (lambda (l) (eql (plist-get l key) start)) lines))
         (last (cl-position-if (lambda (l) (eql (plist-get l end-key) end)) lines :from-end t)))
    (when (or (< start 1) (< end 1) (and (eq side end-side) (> start end)))
      (magit-review--error "Invalid line range %d-%d" start end))
    (unless (or (eq side end-side) (and first last (<= first last)))
      (magit-review--error "%s:%d to %s:%d is not a run of lines in the diff of %s"
                           side start end-side end path))
    (if (and first last (<= first last))
        (let ((run (cl-subseq lines first (1+ last))))
          (cons (magit-review-anchor-from-lines (plist-get file :path)
                                                (plist-get file :old-path) run)
                (magit-review-snippet run)))
      ;; Outside the diff: anchor on the requested side of the file.
      (let* ((old-path (or (and file (plist-get file :old-path)) path))
             (rev (if (eq side 'old) (plist-get target :base) (plist-get target :tip)))
             (content (magit-review--file-lines root rev (if (eq side 'old) old-path path))))
        (unless content
          (magit-review--error "%s does not exist at %s" path
                               (if rev (substring rev 0 7) "base")))
        (when (> end (length content))
          (magit-review--error "%s has only %d lines" path (length content)))
        (cons (list :kind "line" :path (or (and file (plist-get file :path)) path)
                    :old_path old-path
                    :old (and (eq side 'old) (magit-review--range start end))
                    :new (and (eq side 'new) (magit-review--range start end)))
              (cl-loop for i from start to (min end (+ start 29))
                       collect (concat " " (aref content (1- i)))))))))

(defun magit-review-anchor-label (anchor)
  "Return a short human label for ANCHOR."
  (pcase (plist-get anchor :kind)
    ("commit" "(commit)")
    ("file" (plist-get anchor :path))
    (_ (let ((o (plist-get anchor :old)) (n (plist-get anchor :new)))
         (cl-flet ((fmt (r) (let ((s (plist-get r :start)) (e (plist-get r :end)))
                              (if (eql s e) (format "%d" s) (format "%d-%d" s e)))))
           (format "%s:%s" (plist-get anchor :path)
                   (cond (n (fmt n))
                         (o (concat "old " (fmt o))))))))))

;;;; Threads

(defun magit-review-make-thread (anchor body author &optional snippet)
  "Return a new thread on ANCHOR with initial comment BODY by AUTHOR.
SNIPPET is the anchored code, kept to show if the thread gets outdated."
  (let ((now (magit-review--now)))
    (list :id (magit-review--random-id)
          :status "open"
          :outdated nil
          :anchor anchor
          :snippet snippet
          :created_at now
          :updated_at now
          :comments (list (magit-review-make-comment body author))
          :history nil)))

(defun magit-review-make-comment (body author)
  "Return a new comment with BODY by AUTHOR."
  (list :id (magit-review--random-id)
        :author author
        :body (string-trim body)
        :created_at (magit-review--now)
        :edited_at nil))

(defun magit-review-open-p (thread)
  "Return non-nil if THREAD is open."
  (not (equal (plist-get thread :status) "resolved")))

(defun magit-review-last-author (thread)
  "Return the author of THREAD's latest comment."
  (plist-get (car (last (plist-get thread :comments))) :author))

(defun magit-review-awaiting-reply-p (thread me)
  "Return non-nil if THREAD's latest comment is by someone other than ME.
Author names are compared case-insensitively."
  (not (string-equal-ignore-case (or (magit-review-last-author thread) "") (or me ""))))

(defun magit-review-add-thread (root target anchor body author &optional snippet)
  "Add a new thread on ANCHOR to TARGET in ROOT.  Return the thread."
  (when (string-empty-p (string-trim body))
    (magit-review--error "Empty comment"))
  (let ((thread (magit-review-make-thread anchor body author snippet)))
    (magit-review-update root (magit-review-target-key target)
                         (lambda (review)
                           (plist-put review :threads
                                      (append (plist-get review :threads) (list thread))))
                         target)
    thread))

(defun magit-review-all-threads (root)
  "Return a list of (KEY REVIEW THREAD) for all threads in ROOT."
  (cl-loop for key in (magit-review-list-keys root)
           for review = (ignore-errors (magit-review-read root key))
           when review
           append (mapcar (lambda (th) (list key review th))
                          (plist-get review :threads))))

(defun magit-review-find-thread (root id)
  "Return (KEY REVIEW THREAD) for thread or comment ID (a prefix) in ROOT.
If ID names a comment, its thread is returned."
  (let ((matches
         (cl-remove-if-not
          (lambda (entry)
            (let ((th (nth 2 entry)))
              (or (string-prefix-p id (plist-get th :id))
                  (cl-some (lambda (c) (string-prefix-p id (plist-get c :id)))
                           (plist-get th :comments)))))
          (magit-review-all-threads root))))
    (cond ((null matches) (magit-review--error "No thread or comment matches %s" id))
          ((cdr matches) (magit-review--error "Ambiguous id %s" id))
          (t (car matches)))))

(defun magit-review--update-thread (root id fn)
  "Apply FN to the thread with ID (or containing comment ID) in ROOT.
FN returns the new thread, or nil to delete it.  The lookup happens
under the store lock, so a concurrently deleted thread is an error.
Return FN's value."
  (magit-review-with-lock root
    (let ((key (car (magit-review-find-thread root id)))
          result)
      (magit-review-update
       root key
       (lambda (review)
         (let ((threads
                (delq nil
                      (mapcar
                       (lambda (th)
                         (if (or (string-prefix-p id (plist-get th :id))
                                 (cl-some (lambda (c) (string-prefix-p id (plist-get c :id)))
                                          (plist-get th :comments)))
                             (let ((new (funcall fn (copy-tree th))))
                               (when new
                                 (setq new (plist-put new :updated_at (magit-review--now))))
                               (setq result new))
                           th))
                       (plist-get review :threads)))))
           (plist-put review :threads threads))))
      result)))

(defun magit-review-add-reply (root thread-id body author)
  "Add a reply with BODY by AUTHOR to THREAD-ID in ROOT.  Return the comment."
  (when (string-empty-p (string-trim body))
    (magit-review--error "Empty comment"))
  (let ((comment (magit-review-make-comment body author)))
    (magit-review--update-thread
     root thread-id
     (lambda (th)
       (plist-put th :comments (append (plist-get th :comments) (list comment)))))
    comment))

(defun magit-review-set-status (root thread-id status &optional author)
  "Set THREAD-ID in ROOT to STATUS (\"open\" or \"resolved\") by AUTHOR."
  (unless (member status '("open" "resolved"))
    (magit-review--error "Invalid status %s" status))
  (magit-review--update-thread
   root thread-id
   (lambda (th)
     (setq th (plist-put th :status status))
     (if (equal status "resolved")
         (progn (setq th (plist-put th :resolved_by author))
                (plist-put th :resolved_at (magit-review--now)))
       (setq th (plist-put th :resolved_by nil))
       (plist-put th :resolved_at nil)))))

(defun magit-review-edit-comment (root comment-id body)
  "Replace the body of COMMENT-ID in ROOT with BODY."
  (when (string-empty-p (string-trim body))
    (magit-review--error "Empty comment"))
  (magit-review--update-thread
   root comment-id
   (lambda (th)
     (let ((found nil))
       (setq th (plist-put
                 th :comments
                 (mapcar (lambda (c)
                           (if (string-prefix-p comment-id (plist-get c :id))
                               (progn (setq found t)
                                      (setq c (plist-put c :body (string-trim body)))
                                      (plist-put c :edited_at (magit-review--now)))
                             c))
                         (plist-get th :comments))))
       (unless found (magit-review--error "%s is not a comment id" comment-id))
       th))))

(defun magit-review-delete-id (root id)
  "Delete thread ID, or comment ID, in ROOT.
Deleting the only comment of a thread deletes the thread.  Return
`thread' or `comment' depending on what was deleted."
  (let (what)
    (magit-review--update-thread
     root id
     (lambda (th)
       (if (or (string-prefix-p id (plist-get th :id))
               (null (cdr (plist-get th :comments))))
           (progn (setq what 'thread) nil)
         (setq what 'comment)
         (plist-put th :comments
                    (cl-remove-if (lambda (c) (string-prefix-p id (plist-get c :id)))
                                  (plist-get th :comments))))))
    what))

;;;; Re-anchoring

(defun magit-review--blob-diff-hunks (root old-blob new-blob)
  "Return hunks (OLD-START OLD-COUNT NEW-START NEW-COUNT) in ROOT.
They are the changes from OLD-BLOB to NEW-BLOB."
  (if (equal old-blob new-blob)
      nil
    (let ((out (magit-review--git root "diff" "--no-color" "--no-ext-diff"
                                  "-U0" old-blob new-blob))
          hunks)
      (with-temp-buffer
        (insert out)
        (goto-char (point-min))
        (while (re-search-forward
                "^@@ -\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? \\+\\([0-9]+\\)\\(?:,\\([0-9]+\\)\\)? @@"
                nil t)
          (push (list (string-to-number (match-string 1))
                      (if (match-string 2) (string-to-number (match-string 2)) 1)
                      (string-to-number (match-string 3))
                      (if (match-string 4) (string-to-number (match-string 4)) 1))
                hunks)))
      (nreverse hunks))))

(defun magit-review-map-line (hunks line)
  "Map LINE through HUNKS.  Return (NEW-LINE . CHANGED)."
  (let ((delta 0))
    (catch 'done
      (dolist (h hunks)
        (pcase-let ((`(,os ,oc ,ns ,nc) h))
          (cond
           ((and (> oc 0) (<= os line) (< line (+ os oc)))
            ;; LINE was modified or deleted: point at the replacement.
            (throw 'done (cons (max 1 ns) t)))
           ((if (> oc 0) (< (+ os oc -1) line) (< os line))
            (setq delta (+ delta (- nc oc))))
           (t (throw 'done (cons (+ line delta) nil))))))
      (cons (+ line delta) nil))))

(defun magit-review-map-range (hunks range)
  "Map RANGE plist through HUNKS.  Return (NEW-RANGE . CHANGED)."
  (let* ((s (plist-get range :start))
         (e (plist-get range :end))
         (ms (magit-review-map-line hunks s))
         (me (magit-review-map-line hunks e))
         (changed (or (cdr ms) (cdr me)
                      (cl-some (lambda (h)
                                 (pcase-let ((`(,os ,oc ,_ ,_) h))
                                   (if (> oc 0)
                                       (and (< os (1+ e)) (> (+ os oc) s))
                                     ;; Pure insertion after OS, inside the range.
                                     (and (<= s os) (< os e)))))
                               hunks))))
    (cons (list :start (car ms) :end (max (car ms) (car me))) changed)))

(defun magit-review--rename-map (root old-rev new-rev)
  "Return an alist of renamed paths (OLD . NEW) from OLD-REV to NEW-REV in ROOT."
  (when (and old-rev new-rev (not (equal old-rev new-rev)))
    (let ((fields (split-string (magit-review--git root "diff" "--no-ext-diff"
                                                   "-M" "--name-status" "-z"
                                                   old-rev new-rev)
                                "\0" t))
          renames)
      (while fields
        (let ((status (pop fields)))
          (if (string-match-p "\\`[RC]" status)
              (let ((from (pop fields)) (to (pop fields)))
                (when (string-prefix-p "R" status)
                  (push (cons from to) renames)))
            (pop fields))))
      renames)))

(defun magit-review--map-side (root cache old-rev new-rev path range)
  "Map RANGE of PATH from OLD-REV to NEW-REV in ROOT.
CACHE is a hash table shared during one rewrite.  RANGE may be nil, in
which case only PATH is followed through renames.  Return
\(NEW-PATH NEW-RANGE CHANGED)."
  (cond
   ((or (null path) (equal old-rev new-rev)) (list path range nil))
   ((or (null old-rev) (null new-rev)) (list path range (and range t)))
   (t
    (let* ((renames (with-memoization (gethash (list 'renames old-rev new-rev) cache)
                      (magit-review--rename-map root old-rev new-rev)))
           (new-path (if (magit-review--blob root new-rev path)
                         path
                       (or (cdr (assoc path renames)) path))))
      (if (null range)
          (list new-path nil nil)
        (let ((old-blob (magit-review--blob root old-rev path))
              (new-blob (magit-review--blob root new-rev new-path)))
          (if (not (and old-blob new-blob))
              (list new-path range t)
            (let* ((hunks (with-memoization (gethash (list 'hunks old-blob new-blob) cache)
                            (magit-review--blob-diff-hunks root old-blob new-blob)))
                   (mapped (magit-review-map-range hunks range)))
              (list new-path (car mapped) (cdr mapped))))))))))

(defun magit-review-reanchor-thread (root cache thread old-target new-target)
  "Return THREAD re-anchored from OLD-TARGET to NEW-TARGET in ROOT.
CACHE is a hash table shared during one rewrite."
  (let* ((anchor (plist-get thread :anchor))
         (kind (plist-get anchor :kind))
         (ob (plist-get old-target :base)) (nb (plist-get new-target :base))
         (ot (plist-get old-target :tip)) (nt (plist-get new-target :tip))
         (changed nil))
    (unless (equal kind "commit")
      (pcase-let* ((`(,np ,nr ,nc)
                    (magit-review--map-side root cache ot nt (plist-get anchor :path)
                                            (plist-get anchor :new)))
                   (`(,op ,or ,oc)
                    (magit-review--map-side root cache ob nb
                                            (or (plist-get anchor :old_path)
                                                (plist-get anchor :path))
                                            (plist-get anchor :old))))
        (setq anchor (copy-sequence anchor))
        (setq anchor (plist-put anchor :path np))
        (setq anchor (plist-put anchor :old_path op))
        (if (equal kind "file")
            (setq changed (not (or (magit-review--blob root nt np)
                                   (magit-review--blob root nb op))))
          (setq anchor (plist-put anchor :new nr))
          (setq anchor (plist-put anchor :old or))
          (setq changed (or nc oc)))))
    (let ((th (copy-sequence thread)))
      (setq th (plist-put th :anchor anchor))
      (when changed (setq th (plist-put th :outdated t)))
      (plist-put th :history
                 (append (plist-get th :history)
                         (list (list :event "reanchored"
                                     :from ot :to nt
                                     :at (magit-review--now)
                                     :outdated (and changed t))))))))

(defun magit-review--merge-threads (existing incoming)
  "Append INCOMING threads to EXISTING, skipping duplicate ids."
  (append existing
          (cl-remove-if (lambda (th)
                          (cl-find (plist-get th :id) existing
                                   :key (lambda (x) (plist-get x :id)) :test #'equal))
                        incoming)))

(defun magit-review-apply-rewrites (root pairs)
  "Carry reviews in ROOT forward through rewritten commits.
PAIRS is a list of (OLD . NEW) commit ids, as given to the git
post-rewrite hook.  Return a list of (OLD-KEY NEW-KEY THREADS OUTDATED)."
  (let ((map (make-hash-table :test #'equal))
        (cache (make-hash-table :test #'equal))
        results)
    (pcase-dolist (`(,old . ,new) pairs)
      (puthash old new map))
    ;; Resolve chains (a->b, b->c) to their final commit.
    (maphash (lambda (k v)
               (let ((seen (list k)))
                 (while (and (gethash v map) (not (member v seen)))
                   (push v seen)
                   (setq v (gethash v map)))
                 (puthash k v map)))
             map)
    (magit-review-with-lock root
      (dolist (key (magit-review-list-keys root))
        (let* ((review (magit-review-read root key))
               (target (plist-get review :target))
               (tip (plist-get target :tip))
               (base (plist-get target :base))
               (range-p (equal (plist-get target :type) "range"))
               (new-tip (and tip (gethash tip map tip)))
               (new-base (and range-p (gethash base map base))))
          (when (and tip (or (not (equal new-tip tip))
                             (and range-p (not (equal new-base base)))))
            (let* ((new-target
                    (if range-p
                        ;; Becomes a commit target if the range shrank to one commit.
                        (magit-review-range-target root new-base new-tip)
                      (list :type "commit" :tip new-tip
                            :base (car (magit-review--parents root new-tip))
                            :subject (magit-review--commit-subject root new-tip))))
                   (new-key (magit-review-target-key new-target))
                   (threads (mapcar (lambda (th)
                                      (magit-review-reanchor-thread root cache th target new-target))
                                    (plist-get review :threads)))
                   (existing (and (not (equal new-key key))
                                  (magit-review-read root new-key)))
                   (merged (if existing
                               (plist-put existing :threads
                                          (magit-review--merge-threads
                                           (plist-get existing :threads) threads))
                             (plist-put (plist-put (copy-sequence review) :target new-target)
                                        :threads threads))))
              (setq merged (plist-put merged :updated_at (magit-review--now)))
              (magit-review--write root new-key merged)
              (unless (equal new-key key)
                (delete-file (magit-review--key-file root key)))
              (push (list key new-key (length threads)
                          (cl-count-if (lambda (th) (plist-get th :outdated)) threads))
                    results))))))
    (nreverse results)))

(defun magit-review--rebase-in-progress-p (root)
  "Return non-nil if a rebase or similar sequence is in progress in ROOT."
  (cl-some (lambda (p)
             (file-exists-p (expand-file-name
                             (magit-review--git-string root "rev-parse" "--git-path" p)
                             root)))
           '("rebase-merge" "rebase-apply" "sequencer")))

(defun magit-review-orphaned-commits (root commits)
  "Return those COMMITS in ROOT that exist but are unreachable from any ref."
  (let* ((check (magit-review--git-run root (list "cat-file" "--batch-check")
                                       (concat (string-join commits "\n") "\n")))
         (present (cl-loop for line in (split-string (nth 1 check) "\n" t)
                           when (string-match "\\`\\([0-9a-f]+\\) commit" line)
                           collect (match-string 1 line))))
    (when present
      (let ((unreachable (apply #'magit-review--git-lines root "rev-list"
                                (append present '("--not" "--all")))))
        (cl-intersection present unreachable :test #'equal)))))

(defun magit-review-detect-rewrites (root)
  "Guess (OLD . NEW) pairs for reviewed commits in ROOT that were rewritten.
A reviewed commit is considered rewritten when it is no longer
reachable from any ref and exactly one commit reachable from HEAD or a
branch has the same author, author date and (on ties) subject.  Amend
and rebase preserve all three."
  (unless (magit-review--rebase-in-progress-p root)
    (let* ((commits (delete-dups
                     (cl-loop for key in (magit-review-list-keys root)
                              append (split-string key "\\.\\." t))))
           (orphans (and commits (magit-review-orphaned-commits root commits))))
      (when orphans
        (let ((fmt "--format=%H%x00%an%x00%ae%x00%ad%x00%s")
              (candidates (make-hash-table :test #'equal)))
          (dolist (line (magit-review--git-lines root "log" fmt "--date=raw"
                                                 "-n" "2000" "HEAD" "--branches"))
            (pcase-let ((`(,sha ,an ,ae ,ad ,subject) (split-string line "\0")))
              (push (cons sha subject) (gethash (list an ae ad) candidates))))
          (cl-loop
           for old in orphans
           for info = (split-string (magit-review--git root "show" "-s" fmt "--date=raw" old)
                                    "[\0\n]")
           for cands = (gethash (list (nth 1 info) (nth 2 info) (nth 3 info)) candidates)
           for pick = (if (cdr cands)
                          (let ((same (cl-remove-if-not
                                       (lambda (c) (equal (cdr c) (nth 4 info))) cands)))
                            (and (= 1 (length same)) (car same)))
                        (car cands))
           when (and pick (not (equal (car pick) old)))
           collect (cons old (car pick))))))))

;;;; CLI launcher

(defconst magit-review--launcher-marker "# magit-review CLI launcher"
  "Line identifying launchers written by `magit-review-launcher-install'.")

(defun magit-review-launcher-p (file)
  "Return non-nil if FILE is a launcher from `magit-review-launcher-install'."
  (and (file-regular-p file)
       (with-temp-buffer
         (insert-file-contents file nil 0 200)
         (search-forward magit-review--launcher-marker nil t))))

(defun magit-review-launcher-install (file lispdir emacs)
  "Write FILE, a shell launcher running the CLI from LISPDIR with EMACS.
package.el installs each version in its own NAME-VERSION directory and
deletes the old one, so when LISPDIR is gone the launcher uses a
magit-review-VERSION directory next to it.  An existing FILE is
replaced, never written through, so a symlink there keeps its target.
Return FILE."
  (let ((file (expand-file-name file)))
    (make-directory (file-name-directory file) t)
    (when (or (file-exists-p file) (file-symlink-p file))
      (delete-file file))
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region
       (format "#!/bin/sh
%s, written by `magit-review-install-cli'.
# Runs the magit-review package in $lispdir with `emacs --batch'.  If
# a package.el upgrade replaced that directory, uses the new one next
# to it.  Re-run the command if Emacs or the package moves elsewhere.
lispdir=%s
emacs=%s
if [ ! -f \"$lispdir/magit-review-cli.el\" ]; then
  for dir in \"${lispdir%%/*}\"/magit-review-[0-9]*; do
    if [ -f \"$dir/magit-review-cli.el\" ]; then lispdir=$dir; fi
  done
fi
MAGIT_REVIEW_BIN=%s
export MAGIT_REVIEW_BIN
exec \"${MAGIT_REVIEW_EMACS:-$emacs}\" -Q --batch \\
  --eval \"(setq load-prefer-newer t)\" \\
  -L \"$lispdir\" -l magit-review-cli -f magit-review-cli-main -- \"$@\"
"
               magit-review--launcher-marker
               (shell-quote-argument (directory-file-name (expand-file-name lispdir)))
               (shell-quote-argument emacs)
               (shell-quote-argument file))
       nil file nil 'silent))
    (set-file-modes file #o755)
    file))

;;;; Hook

(defconst magit-review--hook-begin "# >>> magit-review >>>")
(defconst magit-review--hook-end "# <<< magit-review <<<")

(defun magit-review--hook-file (root)
  "Return the post-rewrite hook path for ROOT (honours core.hooksPath)."
  (expand-file-name (magit-review--git-string root "rev-parse" "--git-path"
                                              "hooks/post-rewrite")
                    root))

(defun magit-review--hook-block (program emacs &optional store)
  "Return the hook snippet calling PROGRAM with EMACS.
If STORE is non-nil, pass it as --store-dir."
  (format "%s
# Carry review threads forward when commits are amended or rebased.
if [ -z \"$MAGIT_REVIEW_EMACS\" ]; then MAGIT_REVIEW_EMACS=%s; fi
export MAGIT_REVIEW_EMACS
%s%s reanchor --stdin --quiet || true
%s
"
          magit-review--hook-begin
          (shell-quote-argument emacs)
          (shell-quote-argument program)
          (if store (concat " --store-dir " (shell-quote-argument store)) "")
          magit-review--hook-end))

(defun magit-review-hook-store-setting (root)
  "Return the store setting to record in ROOT's hook, or nil.
Locations from git config (or the default) are seen by the hook
itself.  Others (--store-dir, the environment, the Emacs option) may
be missing when git runs the hook, so they are recorded in it."
  (let ((loc (magit-review-store-location root)))
    (unless (member (plist-get loc :source) '("git config magit-review.dir" "default"))
      (plist-get loc :setting))))

(defun magit-review-hook-installed-p (root)
  "Return non-nil if the magit-review post-rewrite hook is installed in ROOT."
  (let ((file (magit-review--hook-file root)))
    (and (file-exists-p file)
         (with-temp-buffer
           (insert-file-contents file)
           (search-forward magit-review--hook-begin nil t)))))

(defun magit-review-hook-install (root program emacs &optional force)
  "Install a post-rewrite hook in ROOT that runs PROGRAM with EMACS.
An existing foreign hook is left untouched unless FORCE, in which case
our block is appended (it must then be the only reader of stdin).  A
store location the hook could not see itself is recorded in it, see
`magit-review-hook-store-setting'.  Return the hook file."
  (let* ((file (magit-review--hook-file root))
         (block (magit-review--hook-block program emacs
                                          (magit-review-hook-store-setting root)))
         (content (and (file-exists-p file)
                       (with-temp-buffer (insert-file-contents file) (buffer-string)))))
    (cond
     ((null content)
      (setq content (concat "#!/bin/sh\n" block)))
     ((string-match (concat "^" (regexp-quote magit-review--hook-begin)
                            "\n\\(?:.*\n\\)*?" (regexp-quote magit-review--hook-end) "\n?")
                    content)
      (setq content (replace-match block t t content)))
     (force
      (setq content (concat content (if (string-suffix-p "\n" content) "" "\n") block)))
     (t (magit-review--error
         "%s already exists; re-run with force to append, or call `%s reanchor --stdin' from it yourself"
         file program)))
    (make-directory (file-name-directory file) t)
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region content nil file nil 'silent))
    (set-file-modes file #o755)
    file))

(defun magit-review-hook-uninstall (root)
  "Remove the magit-review block from ROOT's post-rewrite hook."
  (let ((file (magit-review--hook-file root)))
    (when (file-exists-p file)
      (let ((content (with-temp-buffer (insert-file-contents file) (buffer-string))))
        (when (string-match (concat "^" (regexp-quote magit-review--hook-begin)
                                    "\n\\(?:.*\n\\)*?" (regexp-quote magit-review--hook-end) "\n?")
                            content)
          (setq content (replace-match "" t t content))
          (if (string-match-p "\\`\\(#!/bin/sh\\)?[ \t\n]*\\'" content)
              (delete-file file)
            (let ((coding-system-for-write 'utf-8-unix))
              (write-region content nil file nil 'silent)))
          file)))))

(provide 'magit-review-core)
;;; magit-review-core.el ends here
