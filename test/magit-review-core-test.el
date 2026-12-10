;;; magit-review-core-test.el --- Tests for the core and CLI -*- lexical-binding: t; -*-

;;; Commentary:

;; Run with "make test".  These tests need only Emacs and git.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'magit-review-core)
(require 'magit-review-test-helpers)

(defconst magit-review-test-base
  (magit-review-test-lines "one" "two" "three" "four" "five" "six" "seven" "eight"))

;;;; Pure functions

(ert-deftest magit-review-json-roundtrip ()
  (let* ((value (list :version 1
                      :threads (list (list :id "abc" :outdated nil :snippet nil
                                           :anchor (list :kind "line" :old nil
                                                         :new (list :start 1 :end 2))
                                           :comments (list (list :body "ünï \"q\"\n✓\ttab"
                                                                 :edited_at nil))))))
         (text (magit-review-json-encode value)))
    (should (string-match-p "\"outdated\": false" text))
    (should (string-match-p "\"snippet\": \\[\\]" text))
    (should (string-match-p "\"old\": null" text))
    (should (equal (magit-review-json-decode text) value))))

(ert-deftest magit-review-map-line-through-hunks ()
  ;; Insert 2 lines after line 1, replace line 5 with 3 lines, delete line 8.
  (let ((hunks '((1 0 2 2) (5 1 7 3) (8 1 11 0))))
    (should (equal (magit-review-map-line hunks 1) '(1)))
    (should (equal (magit-review-map-line hunks 2) '(4)))
    (should (equal (magit-review-map-line hunks 4) '(6)))
    (should (equal (cdr (magit-review-map-line hunks 5)) t))
    (should (equal (magit-review-map-line hunks 6) '(10)))
    (should (equal (cdr (magit-review-map-line hunks 8)) t))
    (should (equal (magit-review-map-line hunks 9) '(12)))
    ;; Ranges: unchanged, touching a change, and with an insertion inside.
    (should (equal (magit-review-map-range hunks '(:start 2 :end 4))
                   '((:start 4 :end 6))))
    (should (cdr (magit-review-map-range hunks '(:start 4 :end 6))))
    (should (cdr (magit-review-map-range '((2 0 3 1)) '(:start 1 :end 3))))
    (should-not (cdr (magit-review-map-range '((3 0 4 1)) '(:start 1 :end 3))))))

(ert-deftest magit-review-parse-diff-numbers ()
  (let* ((files (magit-review-parse-diff
                 (concat "diff --git a.txt a.txt\nindex 1..2 100644\n--- a.txt\n+++ a.txt\n"
                         "@@ -1,3 +1,3 @@ ctx\n one\n-two\n+TWO\n three\n"
                         "diff --git old name.txt new name.txt\nsimilarity index 90%\n"
                         "rename from old name.txt\nrename to new name.txt\n"
                         "--- old name.txt\t\n+++ new name.txt\t\n@@ -1 +1,2 @@\n x\n+y\n")))
         (a (car files))
         (b (cadr files)))
    (should (equal (plist-get a :path) "a.txt"))
    (should (equal (mapcar (lambda (l) (list (plist-get l :kind) (plist-get l :old) (plist-get l :new)))
                           (magit-review-diff-file-lines a))
                   '((?\s 1 1) (?- 2 nil) (?+ nil 2) (?\s 3 3))))
    (should (equal (plist-get b :status) "renamed"))
    (should (equal (plist-get b :old-path) "old name.txt"))
    (should (equal (plist-get b :path) "new name.txt"))))

;;;; Store

(ert-deftest magit-review-store-is-hidden-and-threads-work ()
  (magit-review-test-with-repo
   (magit-review-test-commit "init" "a.txt" magit-review-test-base)
   (let* ((root default-directory)
          (target (magit-review-commit-target root "HEAD"))
          (res (magit-review-make-line-anchor root target "a.txt" 2 3))
          (th (magit-review-add-thread root target (car res) "first" "me" (cdr res))))
     (should (equal (magit-review-test-git "status" "--porcelain") ""))
     (should (file-exists-p (expand-file-name ".review/README.md" root)))
     ;; Root commit: base is nil and everything is an added line.
     (should (null (plist-get target :base)))
     (should (equal (plist-get (car res) :new) '(:start 2 :end 3)))
     (should (equal (cdr res) '("+two" "+three")))
     (magit-review-add-reply root (substring (plist-get th :id) 0 5) "second" "agent")
     (magit-review-set-status root (plist-get th :id) "resolved" "agent")
     (let* ((saved (car (magit-review-test-threads)))
            (cid (plist-get (cadr (plist-get saved :comments)) :id)))
       (should (equal (plist-get saved :status) "resolved"))
       (should (equal (plist-get saved :resolved_by) "agent"))
       (should (equal (mapcar (lambda (c) (plist-get c :author)) (plist-get saved :comments))
                      '("me" "agent")))
       (magit-review-edit-comment root cid "second, edited")
       (should (equal (plist-get (cadr (plist-get (car (magit-review-test-threads)) :comments)) :body)
                      "second, edited"))
       (should (eq (magit-review-delete-id root cid) 'comment))
       (should (= 1 (length (plist-get (car (magit-review-test-threads)) :comments))))
       (should (eq (magit-review-delete-id root (plist-get th :id)) 'thread))
       ;; The file goes away with its last thread.
       (should-not (magit-review-list-keys root))))))

(ert-deftest magit-review-lock-is-exclusive-and-stale-locks-break ()
  (magit-review-test-with-repo
   (magit-review-test-commit "init" "a.txt" "x\n")
   (let* ((root default-directory)
          (lock (expand-file-name ".review/.lock" root)))
     (magit-review-with-lock root
       (should (file-directory-p lock))
       ;; Re-entrant in the same process.
       (magit-review-with-lock root (should t)))
     (should-not (file-exists-p lock))
     ;; Another holder: we time out.
     (make-directory lock)
     (let ((magit-review-lock-timeout 0.2))
       (should-error (magit-review-with-lock root t) :type 'magit-review-error))
     ;; Old enough: considered stale and broken.
     (set-file-times lock (time-subtract nil 3600))
     (should (eq 'ok (magit-review-with-lock root 'ok))))))

;;;; Rewrites

(defun magit-review-test--setup-review ()
  "Create a two-commit history with threads on HEAD.  Return thread ids."
  (magit-review-test-commit "base" "a.txt" magit-review-test-base)
  (magit-review-test-commit "change a"
                            "a.txt" (magit-review-test-lines "one" "two" "THREE" "four" "five"
                                                             "six" "SEVEN" "eight"))
  (let* ((root default-directory)
         (target (magit-review-commit-target root "HEAD")))
    (cl-flet ((add (start end side body)
                (let ((res (magit-review-make-line-anchor root target "a.txt" start end side)))
                  (plist-get (magit-review-add-thread root target (car res) body "me" (cdr res))
                             :id))))
      (list :three (add 3 3 'new "on THREE")
            :old-three (add 3 3 'old "on removed three")
            :seven (add 7 7 'new "on SEVEN")
            :context (add 5 6 'new "on five-six")
            :file (plist-get (magit-review-add-thread
                              root target (list :kind "file" :path "a.txt" :old_path "a.txt")
                              "file note" "me")
                             :id)
            :commit (plist-get (magit-review-add-thread root target (list :kind "commit")
                                                        "overall" "me")
                               :id)))))

(defun magit-review-test--thread (id)
  "Return the saved thread ID."
  (nth 2 (magit-review-find-thread default-directory id)))

(ert-deftest magit-review-amend-shifts-and-marks-outdated ()
  (magit-review-test-with-repo
   (let* ((ids (magit-review-test--setup-review))
          (old (magit-review-test-git "rev-parse" "HEAD"))
          ;; Insert two lines at the top and change SEVEN.
          (new (magit-review-test-amend
                "a.txt" (magit-review-test-lines "zero" "zero.5" "one" "two" "THREE" "four"
                                                 "five" "six" "SEVEN!" "eight")))
          (results (magit-review-apply-rewrites default-directory (list (cons old new)))))
     (should (equal (mapcar #'cadr results) (list new)))
     (should-not (file-exists-p (magit-review--key-file default-directory old)))
     (let ((three (magit-review-test--thread (plist-get ids :three)))
           (old-three (magit-review-test--thread (plist-get ids :old-three)))
           (seven (magit-review-test--thread (plist-get ids :seven)))
           (context (magit-review-test--thread (plist-get ids :context))))
       (should (equal (plist-get (plist-get three :anchor) :new) '(:start 5 :end 5)))
       (should-not (plist-get three :outdated))
       ;; The base did not change, so removed-line anchors stay put.
       (should (equal (plist-get (plist-get old-three :anchor) :old) '(:start 3 :end 3)))
       (should-not (plist-get old-three :outdated))
       (should (plist-get seven :outdated))
       (should (equal (plist-get (plist-get context :anchor) :new) '(:start 7 :end 8)))
       (should-not (plist-get context :outdated))
       (should (equal (plist-get (car (plist-get three :history)) :from) old))
       (should-not (plist-get (magit-review-test--thread (plist-get ids :file)) :outdated))
       (should-not (plist-get (magit-review-test--thread (plist-get ids :commit)) :outdated))))))

(ert-deftest magit-review-rebase-onto-changed-base ()
  (magit-review-test-with-repo
   (let* ((ids (magit-review-test--setup-review))
          (old (magit-review-test-git "rev-parse" "HEAD")))
     ;; Change the base commit (prepend a line), then replay the reviewed
     ;; commit on top: both the old and the new side shift by one.
     (magit-review-test-git "checkout" "-q" "-b" "tmp" "HEAD~1")
     (magit-review-test-commit "prepend" "a.txt" (concat "zero\n" magit-review-test-base))
     (magit-review-test-git "checkout" "-q" "main")
     (cl-incf magit-review-test-date 60)
     (magit-review-test-git "rebase" "-q" "tmp")
     (let ((new (magit-review-test-git "rev-parse" "HEAD")))
       (should-not (equal old new))
       ;; No hook installed: detect the rewrite from author identity/date.
       (should (equal (magit-review-detect-rewrites default-directory)
                      (list (cons old new))))
       (magit-review-apply-rewrites default-directory (magit-review-detect-rewrites default-directory))
       (let ((three (magit-review-test--thread (plist-get ids :three)))
             (old-three (magit-review-test--thread (plist-get ids :old-three))))
         (should (equal (plist-get (plist-get three :anchor) :new) '(:start 4 :end 4)))
         (should (equal (plist-get (plist-get old-three :anchor) :old) '(:start 4 :end 4)))
         (should-not (plist-get three :outdated))
         (should-not (plist-get old-three :outdated)))
       ;; Nothing left to detect.
       (should-not (magit-review-detect-rewrites default-directory))))))

(ert-deftest magit-review-squash-merges-reviews ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" magit-review-test-base)
   (let* ((root default-directory)
          (c1 (magit-review-test-commit "one" "b.txt" "b1\nb2\n"))
          (_ (magit-review-add-thread root (magit-review-commit-target root c1)
                                      (car (magit-review-make-line-anchor
                                            root (magit-review-commit-target root c1) "b.txt" 2))
                                      "on b2" "me"))
          (c2 (magit-review-test-commit "two" "c.txt" "c1\n"))
          (_ (magit-review-add-thread root (magit-review-commit-target root c2)
                                      (list :kind "commit") "on two" "me")))
     (magit-review-test-git "reset" "-q" "--soft" "HEAD~2")
     (let ((s (magit-review-test-commit "squashed")))
       (magit-review-apply-rewrites root (list (cons c1 s) (cons c2 s)))
       (should (equal (magit-review-list-keys root) (list s)))
       (let ((threads (magit-review-test-threads s)))
         (should (= 2 (length threads)))
         (should (equal (plist-get (plist-get (car threads) :anchor) :new) '(:start 2 :end 2)))
         (should-not (cl-some (lambda (th) (plist-get th :outdated)) threads)))))))

(ert-deftest magit-review-rename-follows-file ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" magit-review-test-base)
   (let* ((root default-directory)
          (c (magit-review-test-commit "edit" "a.txt" (concat magit-review-test-base "nine\n")))
          (target (magit-review-commit-target root c))
          (res (magit-review-make-line-anchor root target "a.txt" 9)))
     (magit-review-add-thread root target (car res) "on nine" "me")
     ;; Amend to rename the file as well.
     (magit-review-test-git "mv" "a.txt" "renamed.txt")
     (let* ((new (magit-review-test-amend))
            (_ (magit-review-apply-rewrites root (list (cons c new))))
            (th (car (magit-review-test-threads new))))
       (should (equal (plist-get (plist-get th :anchor) :path) "renamed.txt"))
       (should (equal (plist-get (plist-get th :anchor) :new) '(:start 9 :end 9)))
       (should-not (plist-get th :outdated))))))

(ert-deftest magit-review-range-targets ()
  (magit-review-test-with-repo
   (let* ((root default-directory)
          (base (magit-review-test-commit "base" "a.txt" magit-review-test-base))
          (c1 (magit-review-test-commit "c1" "b.txt" "b\n"))
          (_c2 (magit-review-test-commit "c2" "a.txt" (concat magit-review-test-base "nine\n")))
          (range (magit-review-resolve-target root "HEAD~2..HEAD")))
     (should (equal (plist-get range :type) "range"))
     (should (equal (plist-get range :base) base))
     ;; A one-commit range is the commit itself.
     (should (equal (plist-get (magit-review-resolve-target root "HEAD~2..HEAD~1") :type) "commit"))
     (should (equal (plist-get (magit-review-resolve-target root (concat c1 "^-")) :tip) c1))
     (let ((res (magit-review-make-line-anchor root range "a.txt" 9)))
       (magit-review-add-thread root range (car res) "range note" "me"))
     (let* ((old-tip (plist-get range :tip))
            (new-tip (magit-review-test-amend "a.txt" (concat "zero\n" magit-review-test-base "nine\n"))))
       (magit-review-apply-rewrites root (list (cons old-tip new-tip)))
       (let ((th (car (magit-review-test-threads (concat base ".." new-tip)))))
         (should (equal (plist-get (plist-get th :anchor) :new) '(:start 10 :end 10)))
         (should-not (plist-get th :outdated)))))))

;;;; CLI

(ert-deftest magit-review-cli-roundtrip ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" magit-review-test-base)
   (magit-review-test-commit "change" "a.txt" (magit-review-test-lines "one" "TWO" "three"))
   (let* ((created (magit-review-test-cli-json "comment" "HEAD" "--file" "a.txt" "--lines" "2-3"
                                               "--author" "Claude" "-m" "Why ✓?"))
          (id (plist-get created :id)))
     ;; Contiguous run from new line 2 to 3 includes the removed lines between.
     (should (equal (plist-get created :anchor)
                    '(:kind "line" :path "a.txt" :old_path "a.txt"
                            :old (:start 3 :end 3) :new (:start 2 :end 3))))
     (should (equal (plist-get (car (plist-get created :comments)) :author) "Claude"))
     (magit-review-test-cli-ok "reply" (substring id 0 4) "-m" "ok" "--author" "Codex")
     ;; Bodies starting with dashes are not parsed as Emacs options.
     (magit-review-test-cli-ok "reply" id "-m" "--eval (kill-emacs 7) -L /")
     (let ((shown (magit-review-test-cli-json "show" id)))
       (should (equal (plist-get shown :context_kind) "diff"))
       (should (cl-some (lambda (l) (plist-get l :anchored)) (plist-get shown :context)))
       (should (equal (mapcar (lambda (c) (plist-get c :author)) (plist-get shown :comments))
                      '("Claude" "Codex" "Tester"))))
     (should (string-match-p "Why ✓" (magit-review-test-cli-ok "show" id)))
     (should (string-match-p (regexp-quote id) (magit-review-test-cli-ok "diff" "HEAD")))
     (magit-review-test-cli-ok "resolve" id "-m" "done")
     (should (equal (magit-review-test-cli-json "threads") nil))
     (should (= 1 (length (magit-review-test-cli-json "threads" "--all"))))
     (magit-review-test-cli-ok "reopen" id)
     (should (= 1 (length (magit-review-test-cli-json "threads" "HEAD"))))
     (let ((listing (car (magit-review-test-cli-json "list"))))
       (should (equal (plist-get listing :open) 1)))
     ;; File and commit level threads; old-side lines.
     (should (equal (plist-get (plist-get (magit-review-test-cli-json "comment" "HEAD" "--file" "a.txt"
                                                                      "-m" "file") :anchor) :kind)
                    "file"))
     (should (equal (plist-get (plist-get (magit-review-test-cli-json "comment" "HEAD" "-m" "all")
                                          :anchor) :kind)
                    "commit"))
     (should (equal (plist-get (plist-get (magit-review-test-cli-json "comment" "HEAD" "--file" "a.txt"
                                                                      "--line" "5" "--old" "-m" "rm")
                                          :anchor) :old)
                    '(:start 5 :end 5))))))

(ert-deftest magit-review-cli-errors ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" "x\n")
   (should (= 2 (car (magit-review-test-cli "frobnicate"))))
   (should (= 2 (car (magit-review-test-cli "comment" "HEAD" "--line" "1" "-m" "x"))))
   (should (= 2 (car (magit-review-test-cli "comment" "HEAD"))))
   (should (= 1 (car (magit-review-test-cli "reply" "deadbeef" "-m" "x"))))
   (should (= 1 (car (magit-review-test-cli "comment" "HEAD" "--file" "a.txt" "--line" "9" "-m" "x"))))
   (should (= 0 (car (magit-review-test-cli "help"))))))

(ert-deftest magit-review-cli-concurrent-writers-do-not-clobber ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" "x\n")
   (let* ((id (plist-get (magit-review-test-cli-json "comment" "HEAD" "-m" "start") :id))
          (n 8)
          (procs (cl-loop for i below n
                          collect (start-process (format "mr-%d" i) nil magit-review-test-cli
                                                 "reply" id "--author" (format "agent%d" i)
                                                 "-m" (format "reply %d" i)))))
     (while (cl-some #'process-live-p procs) (accept-process-output nil 0.05))
     (should (cl-every (lambda (p) (= 0 (process-exit-status p))) procs))
     (should (= (1+ n) (length (plist-get (car (magit-review-test-threads)) :comments))))
     (should-not (directory-files (expand-file-name ".review" default-directory) nil "\\`\\.tmp-")))))

(ert-deftest magit-review-cli-hook-carries-threads ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" magit-review-test-base)
   (magit-review-test-commit "change" "a.txt" (magit-review-test-lines "one" "TWO"))
   (magit-review-test-cli-ok "install-hook")
   (should (magit-review-hook-installed-p default-directory))
   (let ((id (plist-get (magit-review-test-cli-json "comment" "HEAD" "--file" "a.txt" "--line" "2"
                                                    "-m" "two") :id)))
     (let ((new (magit-review-test-amend "a.txt" (magit-review-test-lines "zero" "one" "TWO"))))
       (let ((th (car (magit-review-test-threads new))))
         (should (equal (plist-get th :id) id))
         (should (equal (plist-get (plist-get th :anchor) :new) '(:start 3 :end 3))))))
   ;; Installing twice keeps a single block; uninstall removes the file.
   (magit-review-test-cli-ok "install-hook")
   (let ((hook (magit-review--hook-file default-directory)))
     (should (= 1 (with-temp-buffer (insert-file-contents hook)
                                    (how-many (regexp-quote magit-review--hook-begin)))))
     (magit-review-test-cli-ok "uninstall-hook")
     (should-not (file-exists-p hook)))
   ;; A foreign hook is never clobbered without --force.
   (let ((hook (magit-review--hook-file default-directory)))
     (magit-review-test-write hook "#!/bin/sh\necho mine\n")
     (should (= 1 (car (magit-review-test-cli "install-hook"))))
     (magit-review-test-cli-ok "install-hook" "--force")
     (should (string-prefix-p "#!/bin/sh\necho mine\n"
                              (with-temp-buffer (insert-file-contents hook) (buffer-string)))))))

(ert-deftest magit-review-launcher-survives-package-upgrade ()
  (let* ((elpa (make-temp-file "mr-elpa" t))
         (old (expand-file-name "magit-review-0.1.0" elpa))
         (bin (expand-file-name "bin/magit-review" elpa))
         (emacs (expand-file-name invocation-name invocation-directory)))
    (unwind-protect
        (magit-review-test-with-repo
          (make-directory old)
          (dolist (f '("magit-review-core.el" "magit-review-cli.el"))
            (copy-file (expand-file-name f magit-review-test-root) (file-name-as-directory old)))
          ;; A symlink at the destination is replaced, not written through.
          (make-directory (file-name-directory bin))
          (magit-review-test-write (expand-file-name "target" elpa) "keep\n")
          (make-symbolic-link (expand-file-name "target" elpa) bin)
          (magit-review-launcher-install bin old emacs)
          (should (magit-review-launcher-p bin))
          (should (equal "keep\n" (with-temp-buffer
                                    (insert-file-contents (expand-file-name "target" elpa))
                                    (buffer-string))))
          ;; package.el installs the new version beside the old one, then
          ;; deletes the old one.
          (rename-file old (expand-file-name "magit-review-0.2.0" elpa))
          (magit-review-test-commit "base" "a.txt" magit-review-test-base)
          (magit-review-test-commit "change" "a.txt" (magit-review-test-lines "one" "TWO"))
          (let ((magit-review-test-cli bin))
            (magit-review-test-cli-ok "install-hook")
            (should (string-match-p (regexp-quote bin)
                                    (with-temp-buffer
                                      (insert-file-contents (magit-review--hook-file default-directory))
                                      (buffer-string))))
            (magit-review-test-cli-ok "comment" "HEAD" "--file" "a.txt" "--line" "2" "-m" "two"))
          (let ((new (magit-review-test-amend "a.txt" (magit-review-test-lines "zero" "one" "TWO"))))
            (should (equal (plist-get (plist-get (car (magit-review-test-threads new)) :anchor) :new)
                           '(:start 3 :end 3)))))
      (delete-directory elpa t))))

(ert-deftest magit-review-cli-reanchor-auto-and-explicit ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" magit-review-test-base)
   (let ((old (magit-review-test-commit "change" "a.txt" (magit-review-test-lines "one" "TWO"))))
     (magit-review-test-cli-ok "comment" "HEAD" "--file" "a.txt" "--line" "2" "-m" "two")
     (let ((new (magit-review-test-amend "a.txt" (magit-review-test-lines "zero" "one" "TWO"))))
       (let ((res (magit-review-test-cli-json "reanchor")))
         (should (equal (plist-get (car res) :from) old))
         (should (equal (plist-get (car res) :to) new)))
       (should (equal (magit-review-test-cli-json "reanchor") nil))
       ;; Explicit form, back to a new amend.
       (let ((newer (magit-review-test-amend "a.txt" (magit-review-test-lines "one" "TWO"))))
         (magit-review-test-cli-ok "reanchor" "--from" new "--to" newer)
         (should (equal (plist-get (plist-get (car (magit-review-test-threads newer)) :anchor) :new)
                        '(:start 2 :end 2))))))))

(ert-deftest magit-review-review-findings-regressions ()
  (magit-review-test-with-repo
   (let ((root default-directory))
     (magit-review-test-commit "base" "f.txt" magit-review-test-base)
     ;; Latin-1 content: raw bytes are stored as U+FFFD instead of failing.
     (let ((coding-system-for-write 'latin-1))
       (magit-review-test-write "l.txt" "caf\351\n"))
     (let ((c (magit-review-test-commit "latin" "f.txt" (concat magit-review-test-base "nine\n"))))
       (magit-review-test-cli-ok "comment" c "--file" "l.txt" "--line" "1" "-m" "enc?")
       (should (string-match-p "�" (car (plist-get (car (magit-review-test-threads c)) :snippet))))
       ;; Empty results are JSON arrays.
       (should (equal (string-trim (magit-review-test-cli-ok "--json" "reanchor")) "[]"))
       (magit-review-test-cli-ok "resolve" (plist-get (car (magit-review-test-threads c)) :id))
       (should (equal (string-trim (magit-review-test-cli-ok "--json" "threads")) "[]"))
       ;; Line 0 is a usage problem, not a crash.
       (should (= 1 (car (magit-review-test-cli "comment" c "--file" "f.txt" "--line" "0" "-m" "x"))))
       ;; File threads and removed-line threads follow renames.
       (magit-review-test-cli-ok "comment" c "--file" "f.txt" "-m" "file")
       (magit-review-test-git "mv" "f.txt" "g.txt")
       (let ((new (magit-review-test-amend)))
         (magit-review-apply-rewrites root (list (cons c new)))
         (let ((file-th (cl-find "file" (magit-review-test-threads new)
                                 :key (lambda (th) (plist-get (plist-get th :anchor) :kind))
                                 :test #'equal)))
           (should (equal (plist-get (plist-get file-th :anchor) :path) "g.txt"))
           (should-not (plist-get file-th :outdated))))))))

(ert-deftest magit-review-squashed-range-becomes-commit ()
  (magit-review-test-with-repo
   (let* ((root default-directory)
          (base (magit-review-test-commit "base" "a.txt" "a\n"))
          (_a (magit-review-test-commit "A" "b.txt" "b\n"))
          (b (magit-review-test-commit "B" "c.txt" "c\n"))
          (range (magit-review-resolve-target root (concat base ".." b))))
     (magit-review-add-thread root range (list :kind "commit") "range" "me")
     (magit-review-test-git "reset" "-q" "--soft" base)
     (let ((s (magit-review-test-commit "squashed")))
       (magit-review-apply-rewrites root (list (cons b s)))
       (should (equal (magit-review-list-keys root) (list s)))
       (should (equal (plist-get (plist-get (magit-review-read root s) :target) :type) "commit"))))))

(ert-deftest magit-review-dead-owner-lock-is-broken ()
  (magit-review-test-with-repo
   (magit-review-test-commit "init" "a.txt" "x\n")
   (let* ((root default-directory)
          (lock (expand-file-name ".lock" (magit-review-ensure-store root)))
          (proc (start-process "dead" nil "true")))
     (while (process-live-p proc) (accept-process-output nil 0.01))
     (make-directory lock)
     (write-region (format "%s %d abcd1234" (system-name) (process-id proc)) nil
                   (expand-file-name "owner" lock))
     (let ((magit-review-lock-timeout 0.5))
       (should (eq 'ok (magit-review-with-lock root 'ok))))
     (should-not (file-exists-p lock))
     ;; A breaker that read a dead owner's token must not remove a lock
     ;; that has since been released and taken by a live process.
     (let ((dead (format "%s %d abcd1234" (system-name) (process-id proc))))
       (make-directory lock)
       (write-region (format "%s %d beef5678" (system-name) (emacs-pid)) nil
                     (expand-file-name "owner" lock))
       (magit-review--break-stale-lock lock dead)
       (should (file-directory-p lock))
       (should-not (file-exists-p (concat lock ".break")))
       (delete-directory lock t))
     ;; A live foreign lock is respected and never removed by us.
     (make-directory lock)
     (write-region (format "%s %d abcd1234" (system-name) (emacs-pid)) nil
                   (expand-file-name "owner" lock))
     (let ((magit-review-lock-timeout 0.2))
       (should-error (magit-review-with-lock root t) :type 'magit-review-error))
     (should (file-directory-p lock)))))

(ert-deftest magit-review-parse-diff-binary-path-with-spaces ()
  (let ((f (car (magit-review-parse-diff
                 "diff --git bin file.dat bin file.dat\nindex 1..2 100644\nBinary files differ\n"))))
    (should (equal (plist-get f :path) "bin file.dat"))
    (should (equal (plist-get f :old-path) "bin file.dat"))
    (should (plist-get f :binary))))

(ert-deftest magit-review-cli-show-file-and-commit-context ()
  (magit-review-test-with-repo
   (let* ((long (mapconcat (lambda (i) (format "line %d" i)) (number-sequence 1 60) "\n"))
          (_base (magit-review-test-commit "base" "a.txt" (concat long "\n") "b.txt" "b\n"))
          (edited (replace-regexp-in-string
                   "line 50" "line 50 changed"
                   (replace-regexp-in-string "line 5$" "line 5 changed" long)))
          (c (magit-review-test-commit "Edit a\n\nA longer body explaining\nthe change." "a.txt"
                                       (concat edited "\n") "b.txt" "b\nbb\n"))
          (file-id (plist-get (magit-review-test-cli-json "comment" c "--file" "a.txt" "-m" "f") :id))
          (commit-id (plist-get (magit-review-test-cli-json "comment" c "-m" "all") :id)))
     ;; File thread: every hunk of the file, with counts.
     (let* ((shown (magit-review-test-cli-json "show" file-id))
            (file (plist-get shown :file)))
       (should (equal (plist-get shown :context_kind) "file_diff"))
       (should (equal (plist-get file :status) "modified"))
       (should (equal (list (plist-get file :added) (plist-get file :deleted)) '(2 2)))
       (should (= 2 (length (plist-get file :hunks))))
       (should-not (plist-get file :truncated))
       (should (cl-some (lambda (l) (equal (plist-get l :text) "line 50 changed"))
                        (plist-get (cadr (plist-get file :hunks)) :lines))))
     (let ((text (magit-review-test-cli-ok "show" file-id)))
       (should (string-match-p "File: a.txt (modified)  \\+2 -2 in 2 hunks" text))
       (should (string-match-p "line 50 changed" text)))
     ;; With a small budget later hunks keep only header and counts.
     (let* ((file (plist-get (magit-review-test-cli-json "show" file-id "--max-lines" "5") :file))
            (hunks (plist-get file :hunks)))
       (should (eq (plist-get file :truncated) t))
       (should (= 5 (length (plist-get (car hunks) :lines))))
       (should (null (plist-get (cadr hunks) :lines)))
       (should (plist-get (cadr hunks) :header)))
     (should (string-match-p "\\[not shown\\]"
                             (magit-review-test-cli-ok "show" file-id "--max-lines" "5")))
     ;; Commit thread: full message and diffstat.
     (let* ((shown (magit-review-test-cli-json "show" commit-id))
            (commit (plist-get shown :commit)))
       (should (equal (plist-get shown :context_kind) "commit"))
       (should (equal (plist-get (car (plist-get commit :commits)) :message)
                      "Edit a\n\nA longer body explaining\nthe change."))
       (should (equal (plist-get commit :files_changed) 2))
       (should (equal (mapcar (lambda (f) (list (plist-get f :path) (plist-get f :added)))
                              (plist-get commit :stat))
                      '(("a.txt" 2) ("b.txt" 1)))))
     (let ((text (magit-review-test-cli-ok "show" commit-id)))
       (should (string-match-p "    A longer body explaining" text))
       (should (string-match-p "2 files changed" text)))
     ;; A range lists every commit's message.
     (let* ((c2 (magit-review-test-commit "Second" "c.txt" "c\n"))
            (rid (plist-get (magit-review-test-cli-json "comment" (concat c "~1.." c2) "-m" "r") :id))
            (commits (plist-get (plist-get (magit-review-test-cli-json "show" rid) :commit) :commits)))
       (should (equal (mapcar (lambda (x) (plist-get x :subject)) commits) '("Edit a" "Second")))))))

(ert-deftest magit-review-cli-threads-needs-reply ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" "a\n")
   (let* ((c (magit-review-test-commit "change" "a.txt" "A\n"))
          (asked (plist-get (magit-review-test-cli-json "comment" c "--author" "Kali"
                                                        "-m" "why?") :id))
          (answered (plist-get (magit-review-test-cli-json "comment" c "--author" "Kali"
                                                           "-m" "and this?") :id))
          (own (plist-get (magit-review-test-cli-json "comment" c "--author" "Agent"
                                                      "-m" "note to self") :id))
          (resolved (plist-get (magit-review-test-cli-json "comment" c "--author" "Kali"
                                                           "-m" "old") :id)))
     (magit-review-test-cli-ok "reply" answered "--author" "agent" "-m" "done")
     (magit-review-test-cli-ok "resolve" resolved "--author" "Kali")
     (cl-flet ((ids (&rest args)
                 (sort (mapcar (lambda (th) (plist-get th :id))
                               (apply #'magit-review-test-cli-json "threads" args))
                       #'string<)))
       ;; Agent still owes a reply only on the first thread (names
       ;; compare case-insensitively); resolved threads are excluded.
       (should (equal (ids "--needs-reply" "--author" "Agent") (list asked)))
       ;; The environment identifies the agent too.
       (let ((process-environment (cons "MAGIT_REVIEW_AUTHOR=Agent" process-environment)))
         (should (equal (ids "--needs-reply") (list asked))))
       ;; From Kali's side: the answered thread and Agent's own note.
       (should (equal (ids "--needs-reply" "--author" "Kali")
                      (sort (list answered own) #'string<)))
       ;; Replying takes a thread off the list; a new reply brings it back.
       (magit-review-test-cli-ok "reply" asked "--author" "Agent" "-m" "because")
       (should (equal (ids "--needs-reply" "--author" "Agent") nil))
       (magit-review-test-cli-ok "reply" asked "--author" "Kali" "-m" "hmm?")
       (should (equal (ids "--needs-reply" "--author" "Agent") (list asked)))
       (should (equal (plist-get (car (magit-review-test-cli-json "threads" "--needs-reply"
                                                                  "--author" "Agent"))
                                 :last_author)
                      "Kali"))
       (should (string-match-p "No resolved threads awaiting a reply from Kali"
                               (magit-review-test-cli-ok "threads" c "--needs-reply"
                                                         "--author" "Kali" "--status" "resolved")))))))

(defmacro magit-review-test-with-global-config (&rest body)
  "Run BODY with a private global git config file bound to `global'."
  (declare (indent 0) (debug t))
  `(let* ((global (make-temp-file "mr-gitconfig"))
          (process-environment (cons (concat "GIT_CONFIG_GLOBAL=" global) process-environment)))
     (unwind-protect (progn (magit-review-clear-store-cache) ,@body)
       (magit-review-clear-store-cache)
       (delete-file global))))

(ert-deftest magit-review-store-location-precedence ()
  (magit-review-test-with-repo
   (magit-review-test-with-global-config
    (magit-review-test-commit "base" "a.txt" "a\n")
    (let* ((root default-directory)
           (base (file-name-as-directory (make-temp-file "mr-base" t)))
           (other (file-name-as-directory (make-temp-file "mr-other" t))))
      (cl-flet ((loc () (magit-review-clear-store-cache) (magit-review-store-location root)))
        ;; Default: in the worktree.
        (should (equal (plist-get (loc) :dir) (expand-file-name ".review/" root)))
        (should (equal (plist-get (loc) :source) "default"))
        ;; Emacs option, then $MAGIT_REVIEW_DEFAULT_DIR (what Emacs exports).
        (let ((process-environment (cons (concat "MAGIT_REVIEW_DEFAULT_DIR=" other) process-environment)))
          (should (string-prefix-p other (plist-get (loc) :dir)))
          (let ((magit-review-store-directory base))
            (should (string-prefix-p base (plist-get (loc) :dir)))
            (should (equal (plist-get (loc) :source) "magit-review-store-directory"))))
        ;; Global git config beats the Emacs option...
        (magit-review-test-git "config" "--global" "magit-review.dir" (concat base "global"))
        (let ((magit-review-store-directory other))
          (should (string-prefix-p (concat base "global/") (plist-get (loc) :dir)))
          (should (equal (plist-get (loc) :source) "git config magit-review.dir")))
        ;; ...per-repo config beats global, including back to in-repo...
        (magit-review-test-git "config" "magit-review.dir" "in-repo")
        (should (equal (plist-get (loc) :dir) (expand-file-name ".review/" root)))
        ;; ...the environment beats git config, and --store-dir beats everything.
        (let ((process-environment (cons (concat "MAGIT_REVIEW_DIR=" base) process-environment)))
          (should (equal (plist-get (loc) :source) "$MAGIT_REVIEW_DIR"))
          (should (string-prefix-p base (plist-get (loc) :dir)))
          (let ((magit-review-store-override "in-repo"))
            (should (equal (plist-get (loc) :source) "--store-dir"))
            (should (equal (plist-get (loc) :dir) (expand-file-name ".review/" root)))))
        ;; ~ is expanded; relative paths are rejected.
        (let ((magit-review-store-override "~/mr-store-test"))
          (should (string-prefix-p (expand-file-name "~/mr-store-test/") (plist-get (loc) :dir))))
        (let ((magit-review-store-override "relative/dir"))
          (should-error (loc) :type 'magit-review-error)))
      (delete-directory base t)
      (delete-directory other t)))))

(ert-deftest magit-review-external-store-end-to-end ()
  (let* ((parent (file-name-as-directory (make-temp-file "mr-parent" t)))
         (base (expand-file-name "stores/" parent))
         (process-environment (magit-review-test-env))
         (magit-review-test-date 1700000000))
    (unwind-protect
        (magit-review-test-with-global-config
         (magit-review-test-git "config" "--global" "magit-review.dir" base)
         (cl-flet ((make-repo (dir)
                     (make-directory dir t)
                     (let ((default-directory dir))
                       (magit-review-test-git "init" "-q" "-b" "main")
                       (magit-review-test-git "config" "user.name" "Tester")
                       (magit-review-test-git "config" "user.email" "t@example.com")
                       (magit-review-test-commit "base" "a.txt" "a\n")
                       (magit-review-test-commit "change" "a.txt" "A\nb\n"))))
           (let ((one (expand-file-name "one/proj/" parent))
                 (two (expand-file-name "two/proj/" parent)))
             (make-repo one)
             (make-repo two)
             (let* ((default-directory one)
                    (path (magit-review-test-cli-json "path"))
                    (store (plist-get path :path)))
               ;; Readable, per-repository directory under the base.
               (should (equal (plist-get path :source) "git config magit-review.dir"))
               (should (eq (plist-get path :external) t))
               (should (string-match-p "/stores/proj-[0-9a-f]\\{10\\}/\\'" store))
               (should-not (plist-get path :exists))
               (magit-review-test-cli-ok "comment" "HEAD" "--file" "a.txt" "--line" "1" "-m" "one")
               (should (file-exists-p (expand-file-name "README.md" store)))
               (should (string-match-p (regexp-quote (directory-file-name one))
                                       (with-temp-buffer
                                         (insert-file-contents (expand-file-name "README.md" store))
                                         (buffer-string))))
               ;; Nothing inside the worktree, info/exclude untouched.
               (should-not (file-exists-p (expand-file-name ".review" one)))
               (should-not (string-match-p "review"
                                           (with-temp-buffer
                                             (ignore-errors (insert-file-contents ".git/info/exclude"))
                                             (buffer-string))))
               (should (equal (magit-review-test-git "status" "--porcelain") ""))
               ;; Same basename elsewhere: a different store.
               (let ((default-directory two))
                 (should-not (equal (plist-get (magit-review-test-cli-json "path") :path) store))
                 (should (equal (magit-review-test-cli-json "threads") nil)))
               ;; A linked worktree shares the repository's store.
               (magit-review-test-git "worktree" "add" "-q" (expand-file-name "wt" parent) "HEAD")
               (let ((default-directory (expand-file-name "wt/" parent)))
                 (should (equal (plist-get (magit-review-test-cli-json "path") :path) store))
                 (should (= 1 (length (magit-review-test-cli-json "threads")))))
               ;; The hook follows git config without recording a location...
               (magit-review-test-cli-ok "install-hook")
               (should-not (string-match-p "--store-dir"
                                           (with-temp-buffer
                                             (insert-file-contents (magit-review--hook-file one))
                                             (buffer-string))))
               ;; ...and carries threads through an amend inside the external store.
               (let ((new (magit-review-test-amend "a.txt" "zero\nA\nb\n")))
                 (should (file-exists-p (expand-file-name (concat new ".json") store)))
                 (should (equal (plist-get (plist-get (plist-get (car (magit-review-test-cli-json
                                                                       "threads"))
                                                                 :anchor)
                                                      :new)
                                           :start)
                                2)))
               ;; Badge-relevant listing, reanchor and list all see it.
               (should (= 1 (length (magit-review-test-cli-json "list"))))
               (should (equal (magit-review-test-cli-json "reanchor") nil))
               ;; A per-repo override back to in-repo.
               (magit-review-test-git "config" "magit-review.dir" "in-repo")
               (should (equal (file-truename (plist-get (magit-review-test-cli-json "path") :path))
                              (file-truename (expand-file-name ".review/" one))))
               (magit-review-test-git "config" "--unset" "magit-review.dir")
               ;; --store-dir (or the environment) is recorded in the hook.
               (let ((alt (expand-file-name "alt/" parent)))
                 (magit-review-test-cli-ok "--store-dir" alt "install-hook")
                 (should (string-match-p (concat "--store-dir " (regexp-quote (shell-quote-argument alt)))
                                         (with-temp-buffer
                                           (insert-file-contents (magit-review--hook-file one))
                                           (buffer-string))))
                 (let ((process-environment (cons (concat "MAGIT_REVIEW_DIR=" alt) process-environment)))
                   (should (string-prefix-p alt (plist-get (magit-review-test-cli-json "path") :path)))))
               ;; Relative locations are an error.
               (should (= 1 (car (magit-review-test-cli "--store-dir" "rel/dir" "path"))))))))
      (delete-directory parent t))))

(ert-deftest magit-review-store-inside-worktree-is-excluded ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" "a\n")
   (magit-review-test-cli-ok "--store-dir" (expand-file-name "tmp/reviews" default-directory)
                             "comment" "HEAD" "-m" "x")
   (should (string-match-p "^/tmp/reviews/[^/]+/$"
                           (with-temp-buffer (insert-file-contents ".git/info/exclude")
                                             (buffer-string))))
   (should (equal (magit-review-test-git "status" "--porcelain") ""))))

(ert-deftest magit-review-cli-ranges-across-sides ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "a.txt" (magit-review-test-lines "one" "two" "three"))
   (magit-review-test-commit "change" "a.txt" (magit-review-test-lines "one" "TWO" "three"))
   (cl-flet ((anchor (spec &rest more)
               (plist-get (apply #'magit-review-test-cli-json "comment" "HEAD" "--file" "a.txt"
                                 "--lines" spec "-m" "x" more)
                          :anchor)))
     ;; From the removed line to the added line that replaced it.
     (let ((a (anchor "old:2-new:2")))
       (should (equal (plist-get a :old) '(:start 2 :end 2)))
       (should (equal (plist-get a :new) '(:start 2 :end 2))))
     ;; An unprefixed endpoint uses the default side (new, or --old).
     (should (equal (plist-get (anchor "old:2-3") :new) '(:start 2 :end 3)))
     (should (equal (plist-get (anchor "2-3" "--old") :old) '(:start 2 :end 3)))
     ;; Backwards across sides is rejected, and so is a bad spec.
     (should (= 1 (car (magit-review-test-cli "comment" "HEAD" "--file" "a.txt"
                                              "--lines" "new:2-old:2" "-m" "x"))))
     (should (= 2 (car (magit-review-test-cli "comment" "HEAD" "--file" "a.txt"
                                              "--lines" "mid:2" "-m" "x")))))))

(provide 'magit-review-core-test)
;;; magit-review-core-test.el ends here
