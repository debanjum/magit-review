;;; magit-review-ui-test.el --- Tests for the Magit front-end -*- lexical-binding: t; -*-

;;; Commentary:

;; Drives real Magit revision, diff and log buffers in batch mode.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'magit-review-test-helpers)
(require 'magit-review)

(setq magit-review-poll-interval nil)

(defmacro magit-review-test-with-magit (&rest body)
  "Run BODY in a fresh repository with `magit-review-mode' on."
  (declare (indent 0) (debug t))
  `(magit-review-test-with-repo
    (let ((magit-review-author nil)
          (magit-review--heads (make-hash-table :test #'equal)))
      (magit-review-mode 1)
      (unwind-protect (progn ,@body)
        (magit-review-mode -1)
        (dolist (buf (buffer-list))
          (when (with-current-buffer buf (derived-mode-p 'magit-mode))
            (kill-buffer buf)))))))

(defun magit-review-test--setup ()
  "Create a base and a reviewed commit; return the reviewed commit id."
  (magit-review-test-commit "base" "a.txt"
                            (magit-review-test-lines "one" "two" "three" "four" "five" "six"))
  (magit-review-test-commit "change" "a.txt"
                            (magit-review-test-lines "one" "TWO" "three" "four" "five" "six" "seven")))

(defun magit-review-test--show (rev)
  "Show REV and return its revision buffer."
  (magit-show-commit rev)
  (magit-get-mode-buffer 'magit-revision-mode))

(defun magit-review-test--goto (regexp)
  "Move to the beginning of the line matching REGEXP."
  (goto-char (point-min))
  (re-search-forward regexp)
  (goto-char (pos-bol)))

(defun magit-review-test--after-strings ()
  "Return the after-strings of review overlays, in buffer order."
  (cl-loop for ov in (sort (overlays-in (point-min) (point-max))
                           (lambda (a b) (< (overlay-start a) (overlay-start b))))
           when (and (overlay-get ov 'magit-review) (overlay-get ov 'after-string))
           collect (cons (buffer-substring-no-properties (overlay-start ov) (overlay-end ov))
                         (substring-no-properties (overlay-get ov 'after-string)))))

(defun magit-review-test--add (anchor body &optional rev)
  "Add a thread on ANCHOR with BODY to REV (default HEAD)."
  (let ((target (magit-review-commit-target default-directory (or rev "HEAD"))))
    (magit-review-add-thread default-directory target anchor body "Claude")))

(ert-deftest magit-review-ui-renders-without-touching-text ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                           "on TWO")
   (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old (:start 2 :end 2) :new nil)
                           "on removed two")
   (magit-review-test--add '(:kind "file" :path "a.txt" :old_path "a.txt") "on file")
   (magit-review-test--add '(:kind "commit") "on commit")
   (magit-review-test--add '(:kind "commit") "again on commit")
   (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 1 :end 1))
                           "outside hunk? no, context")
   (with-current-buffer (magit-review-test--show "HEAD")
     (should magit-review-buffer-mode)
     (should (equal (plist-get magit-review--target :type) "commit"))
     (let ((text (buffer-string))
           (strings (magit-review-test--after-strings)))
       ;; Threads sit below their lines; file threads below the heading.
       (should (equal (mapcar #'car strings)
                      '("modified   a.txt" " one" "-two" "+TWO")))
       (should (string-match-p "on file" (cdr (nth 0 strings))))
       (should (string-match-p "on removed two" (cdr (nth 2 strings))))
       (should (string-match-p "on TWO" (cdr (nth 3 strings))))
       ;; Every commit thread shows above the diff, oldest first.
       (should (cl-some (lambda (ov) (and (overlay-get ov 'magit-review)
                                          (string-match-p "on commit\\(?:.\\|\n\\)*again on commit"
                                                          (or (overlay-get ov 'before-string) ""))))
                        (overlays-in (point-min) (point-max))))
       ;; Re-rendering and refreshing never change the buffer text.
       (magit-review--render)
       (should (equal text (buffer-string)))
       (magit-refresh-buffer)
       (should (equal text (buffer-string)))
       (should (= 4 (length (magit-review-test--after-strings))))
       ;; Thread lookup at point.
       (magit-review-test--goto "^\\+TWO")
       (should (equal (length (magit-review--ids-at-point)) 1))
       ;; Navigation visits threads in order.
       (goto-char (point-min))
       (magit-review-next-thread)
       (magit-review-next-thread)
       (should (looking-at " one"))
       (magit-review-next-thread)
       (should (looking-at "-two"))
       (magit-review-previous-thread)
       (should (looking-at " one"))
       ;; Hiding replaces threads with counts.
       (magit-review-toggle-display)
       (should (cl-every (lambda (s) (string-match-p "\\`  \\[1 thread\\]\\'" (cdr s)))
                         (magit-review-test--after-strings)))
       (magit-review-toggle-display)
       (should (string-match-p "on TWO" (cdr (car (last (magit-review-test--after-strings))))))))))

(ert-deftest magit-review-ui-anchors-at-point ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (with-current-buffer (magit-review-test--show "HEAD")
     (cl-flet ((anchor-at (re) (magit-review-test--goto re) (car (magit-review--anchor-at-point))))
       (should (equal (anchor-at "^\\+TWO")
                      '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))))
       (should (equal (anchor-at "^-two")
                      '(:kind "line" :path "a.txt" :old_path "a.txt" :old (:start 2 :end 2) :new nil)))
       (should (equal (anchor-at "^ three")
                      '(:kind "line" :path "a.txt" :old_path "a.txt"
                              :old (:start 3 :end 3) :new (:start 3 :end 3))))
       (should (equal (plist-get (anchor-at "^modified") :kind) "file"))
       (should (equal (plist-get (anchor-at "^Author") :kind) "commit"))
       ;; On a hunk heading: the whole hunk.
       (should (equal (anchor-at "^@@")
                      '(:kind "line" :path "a.txt" :old_path "a.txt"
                              :old (:start 1 :end 6) :new (:start 1 :end 7))))
       ;; A region from -two through +TWO covers both sides.
       (magit-review-test--goto "^-two")
       (set-mark (point))
       (forward-line 2)
       (activate-mark)
       (transient-mark-mode 1)
       (should (equal (car (magit-review--anchor-at-point))
                      '(:kind "line" :path "a.txt" :old_path "a.txt"
                              :old (:start 2 :end 2) :new (:start 2 :end 2))))
       (deactivate-mark)))))

(ert-deftest magit-review-ui-compose-and-act ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (with-current-buffer (magit-review-test--show "HEAD")
     (magit-review-test--goto "^\\+seven")
     (let ((compose (magit-review-comment)))
       (with-current-buffer compose
         (should magit-review-edit-mode)
         (insert "Please explain seven.")
         (magit-review-edit-finish)))
     (let ((th (car (magit-review-test-threads))))
       (should (equal (plist-get (plist-get th :anchor) :new) '(:start 7 :end 7)))
       (should (equal (plist-get (car (plist-get th :comments)) :author) "Tester"))
       (should (equal (plist-get th :snippet) '("+seven"))))
     (should (string-match-p "Please explain seven" (cdr (car (magit-review-test--after-strings)))))
     ;; Reply from the commented line.
     (magit-review-test--goto "^\\+seven")
     (with-current-buffer (magit-review-reply)
       (insert "Because.")
       (magit-review-edit-finish))
     (should (= 2 (length (plist-get (car (magit-review-test-threads)) :comments))))
     ;; Resolve collapses the thread to one line.
     (magit-review-test--goto "^\\+seven")
     (magit-review-toggle-resolved)
     (should (equal (plist-get (car (magit-review-test-threads)) :status) "resolved"))
     (let ((s (cdr (car (magit-review-test--after-strings)))))
       (should (string-match-p "✓ resolved" s))
       (should-not (string-match-p "Because" s)))
     (magit-review-test--goto "^\\+seven")
     (magit-review-toggle-thread)
     (should (string-match-p "Because" (cdr (car (magit-review-test--after-strings)))))
     ;; Delete it.
     (magit-review-test--goto "^\\+seven")
     (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Whole thread"))
               ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
       (magit-review-delete))
     (should-not (magit-review-test-threads))
     (should-not (magit-review-test--after-strings)))))

(ert-deftest magit-review-ui-range-diff-buffer ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (magit-review-test-commit "more" "b.txt" "bee\n")
   (magit-diff-range "HEAD~2..HEAD")
   (with-current-buffer (magit-get-mode-buffer 'magit-diff-mode)
     (should (equal (plist-get magit-review--target :type) "range"))
     (magit-review-test--goto "^\\+bee")
     (with-current-buffer (magit-review-comment)
       (insert "range note")
       (magit-review-edit-finish))
     (should (string-match-p "range note" (cdr (car (magit-review-test--after-strings)))))
     (should (= 1 (length (magit-review-test-threads (magit-review-target-key magit-review--target))))))
   ;; Unstaged changes are not reviewable, and stay untouched.
   (magit-review-test-write "a.txt" "changed\n")
   (magit-diff-unstaged)
   (with-current-buffer (magit-get-mode-buffer 'magit-diff-mode)
     (should-not magit-review--target)
     (should-not (magit-review-test--after-strings)))))

(ert-deftest magit-review-ui-hunk-commands-still-work ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                           "on TWO")
   (with-current-buffer (magit-review-test--show "HEAD")
     (magit-review-test--goto "^\\+TWO")
     (should (magit-review-test--after-strings))
     ;; Reverse the hunk from the revision buffer into the worktree.
     (let ((magit-no-confirm '(reverse)))
       (magit-reverse))
     (should (equal (with-temp-buffer (insert-file-contents "a.txt") (buffer-string))
                    (magit-review-test-lines "one" "two" "three" "four" "five" "six"))))))

(ert-deftest magit-review-ui-log-counts-and-auto-reanchor ()
  (magit-review-test-with-magit
   (let ((old (magit-review-test--setup)))
     (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                             "on TWO")
     (magit-log-setup-buffer (list "main") nil nil)
     (with-current-buffer (magit-get-mode-buffer 'magit-log-mode)
       (let ((strings (magit-review-test--after-strings)))
         (should (= 1 (length strings)))
         (should (string-prefix-p (car (car strings)) old))
         (should (equal (cdr (car strings)) " ●1"))
         ;; A thread where you (Tester) wrote last is waiting on others.
         (magit-review-add-thread default-directory (magit-review-commit-target default-directory old)
                                  (list :kind "commit") "my question" "Tester")
         (magit-review--render-log)
         (let ((s (cl-some (lambda (ov) (overlay-get ov 'after-string))
                           (overlays-in (point-min) (point-max)))))
           (should (equal (substring-no-properties s) " ●1 ○1"))
           (should (eq (get-text-property 1 'face s) 'magit-review-count))
           (should (eq (get-text-property 4 'face s) 'magit-review-count-waiting)))
         (should (string-match-p "1 open awaiting your reply, 1 open waiting on others, 0 resolved"
                                 (cl-some (lambda (ov) (overlay-get ov 'help-echo))
                                          (overlays-in (point-min) (point-max)))))))
     ;; Amend without a hook: the next refresh carries the thread forward.
     (let ((new (magit-review-test-amend "a.txt" (magit-review-test-lines
                                                  "zero" "one" "TWO" "three" "four" "five"
                                                  "six" "seven"))))
       (with-current-buffer (magit-review-test--show new)
         (let ((strings (magit-review-test--after-strings)))
           (should (equal (car (car strings)) "+TWO"))
           (should (string-match-p "on TWO" (cdr (car strings))))))
       (should (equal (magit-review-list-keys default-directory) (list new)))))))

(ert-deftest magit-review-ui-edit-list-and-reverse ()
  (magit-review-test-with-magit
   (let ((commit (magit-review-test--setup)))
     (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                             "on TWO")
     ;; Edit the comment through the compose buffer.
     (with-current-buffer (magit-review-test--show "HEAD")
       (magit-review-test--goto "^\\+TWO")
       (with-current-buffer (magit-review-edit)
         (should (equal (buffer-string) "on TWO"))
         (erase-buffer)
         (insert "on TWO, edited")
         (magit-review-edit-finish))
       (let ((c (car (plist-get (car (magit-review-test-threads)) :comments))))
         (should (equal (plist-get c :body) "on TWO, edited"))
         (should (plist-get c :edited_at))))
     ;; The thread list shows it and visits it.
     (magit-review-list)
     (with-current-buffer (format "*magit-review: %s*"
                                  (file-name-nondirectory (directory-file-name default-directory)))
       (should (= 1 (length tabulated-list-entries)))
       (goto-char (point-min))
       (should (equal (car (tabulated-list-get-id)) commit))
       (magit-review-list-visit))
     (with-current-buffer (window-buffer (selected-window))
       (should (derived-mode-p 'magit-revision-mode))
       (should (looking-at "\\+TWO")))
     ;; A reversed diff swaps sides: the added line shows as removed.
     (magit-diff-range "HEAD~1..HEAD" '("-R"))
     (with-current-buffer (magit-get-mode-buffer 'magit-diff-mode)
       (should (equal (plist-get magit-review--target :tip) commit))
       (should (equal (car (car (magit-review-test--after-strings))) "-TWO"))
       (magit-review-test--goto "^\\+two")
       (should (equal (car (magit-review--anchor-at-point))
                      '(:kind "line" :path "a.txt" :old_path "a.txt"
                              :old (:start 2 :end 2) :new nil)))))))

(ert-deftest magit-review-ui-with-diffstat ()
  "Magit's default revision args include --stat, which adds file sections."
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                           "on TWO")
   (magit-review-test--add '(:kind "file" :path "a.txt" :old_path "a.txt") "on file")
   (magit-show-commit "HEAD" '("--stat" "--no-ext-diff"))
   (with-current-buffer (magit-get-mode-buffer 'magit-revision-mode)
     (should (save-excursion (goto-char (point-min)) (re-search-forward "^a.txt +|" nil t)))
     (let ((strings (magit-review-test--after-strings)))
       (should (equal (mapcar #'car strings) '("modified   a.txt" "+TWO")))
       (should (string-match-p "on TWO" (cdr (nth 1 strings))))))))

(ert-deftest magit-review-ui-wrap-body ()
  (let* ((para (concat "This is a long unwrapped paragraph that an agent produced in one go, "
                       "with a https://example.com/a/very/long/url/that/must/not/be/broken/at/all "
                       "and more words after it."))
         (body (string-join
                (list para
                      ""
                      "- a list item that is also quite long and needs to wrap onto a second line"
                      "> a quoted remark that is long enough to need wrapping as well, really"
                      "```elisp"
                      "(defun very-long-function-name (argument-one argument-two argument-three) nil)"
                      "```"
                      ""
                      "    indented code block line that is definitely longer than forty columns"
                      ""
                      "| column one | column two | column three | column four | column five |"
                      "|------------|------------|--------------|-------------|-------------|"
                      "short line")
                "\n"))
         (lines (magit-review--wrap-body body 40)))
    ;; Prose wraps to the width; a long URL stays whole on its own line.
    (should (cl-every (lambda (l) (or (<= (string-width l) 40)
                                      (string-match-p "https://\\|(defun\\|^    \\||" l)))
                      lines))
    (should (member "https://example.com/a/very/long/url/that/must/not/be/broken/at/all" lines))
    ;; List items hang under their text; quotes repeat their marker.
    (should (member "- a list item that is also quite long" lines))
    (should (member "  and needs to wrap onto a second line" lines))
    (should (= 2 (cl-count-if (lambda (l) (string-prefix-p "> " l)) lines)))
    ;; Code, indented code and tables are untouched.
    (dolist (verbatim '("(defun very-long-function-name (argument-one argument-two argument-three) nil)"
                        "    indented code block line that is definitely longer than forty columns"
                        "| column one | column two | column three | column four | column five |"
                        "short line" ""))
      (should (member verbatim lines)))
    ;; No wrapping when width is nil.
    (should (equal (magit-review--wrap-body body nil) (split-string body "\n")))
    ;; Text inside a fence is never wrapped even if it looks like prose.
    (should (equal (magit-review--wrap-body (concat "~~~\n" para "\n~~~") 40)
                   (list "~~~" para "~~~")))))

(ert-deftest magit-review-ui-renders-wrapped-comments ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                           (concat (string-join (make-list 30 "word") " ")
                                   "\n```\n" (make-string 70 ?x) "\n```"))
   (let ((magit-review-wrap-width 50))
     (with-current-buffer (magit-review-test--show "HEAD")
       (let ((rows (split-string (cdr (car (last (magit-review-test--after-strings)))) "\n")))
         (should (cl-every (lambda (r) (or (<= (string-width r) 51) (string-match-p "xxxx" r)))
                           rows))
         (should (> (cl-count-if (lambda (r) (string-match-p "word" r)) rows) 2))
         (should (cl-some (lambda (r) (string-match-p (make-string 70 ?x) r)) rows)))))))

(ert-deftest magit-review-ui-list-awaiting-reply ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   ;; `magit-review-test--add' writes as Claude; you are Tester.
   (let ((mine (plist-get (magit-review-test--add '(:kind "commit") "agent asks") :id))
         (answered (plist-get (magit-review-test--add '(:kind "commit") "agent again") :id)))
     (magit-review-add-reply default-directory answered "answered" "Tester")
     (magit-review-list)
     (with-current-buffer (format "*magit-review: %s*"
                                  (file-name-nondirectory (directory-file-name default-directory)))
       (should (= 2 (length tabulated-list-entries)))
       (magit-review-list-toggle-awaiting)
       (should (equal (mapcar (lambda (e) (cadr (car e))) tabulated-list-entries) (list mine)))
       (magit-review-list-toggle-awaiting)
       (should (= 2 (length tabulated-list-entries)))))))

(ert-deftest magit-review-ui-badges ()
  (should (equal (magit-review--badge '(2 0 0)) "●2"))
  (should (equal (magit-review--badge '(0 3 1)) "○3"))
  (should (equal (magit-review--badge '(2 3 1)) "●2 ○3"))
  (should (equal (magit-review--badge '(0 0 4)) "✓"))
  (should (equal (magit-review--badge '(0 0 0)) ""))
  (let ((threads (list (list :status "open" :comments '((:author "Claude"))) ; awaiting
                       (list :status "open" :comments '((:author "Claude") (:author "tester"))) ; waiting
                       (list :status "resolved" :comments '((:author "Claude"))))))
    (should (equal (magit-review--thread-counts threads "Tester") '(1 1 1)))))

(defun magit-review-test--revision-window-state ()
  "Return (COMMIT LINE) shown in the selected window's revision buffer."
  (with-current-buffer (window-buffer (selected-window))
    (list (plist-get magit-review--target :tip)
          (buffer-substring-no-properties (pos-bol) (pos-eol)))))

(ert-deftest magit-review-ui-cross-commit-navigation ()
  (magit-review-test-with-magit
   (let* ((magit-review-navigation-scope 'all)
          (_ (magit-review-test-commit "base" "a.txt" "a\n"))
          (c1 (magit-review-test-commit "one" "b.txt" "b1\nb2\n"))
          (c2 (magit-review-test-commit "two" "c.txt" "c1\n"))
          (_unreviewed (magit-review-test-commit "plain" "d.txt" "d\n"))
          (c3 (magit-review-test-commit "three" "e.txt" "e1\ne2\n"))
          (root default-directory))
     (cl-flet ((add (commit line body author)
                 (let ((target (magit-review-commit-target root commit)))
                   (magit-review-add-thread
                    root target
                    (list :kind "line" :path (car (split-string (magit-review--git root "show" "--format="
                                                                                   "--name-only" commit)))
                          :old_path nil :old nil :new (list :start line :end line))
                    body author))))
       (add c1 1 "c1 first, agent asks" "Claude")
       (add c1 2 "c1 second" "Claude")
       (add c2 1 "c2 mine" "Tester")         ; waiting on others
       (add c3 1 "c3 agent asks" "Claude")
       (magit-review-set-status root (plist-get (add c3 2 "c3 done" "Claude") :id) "resolved" "Tester"))
     (magit-show-commit c3)
     (select-window (get-buffer-window (magit-get-mode-buffer 'magit-revision-mode)))
     (goto-char (point-min))
     ;; Within the commit: both threads (resolved included in `all').
     (magit-review-next-thread)
     (should (equal (cadr (magit-review-test--revision-window-state)) "+e1"))
     (magit-review-next-thread)
     (should (equal (cadr (magit-review-test--revision-window-state)) "+e2"))
     ;; Past the last thread: preview only, stay in the commit.
     (let ((last-command 'magit-reverse))
       (magit-review-next-thread))
     (should (equal (car (magit-review-test--revision-window-state)) c3))
     (should (equal (nth 2 magit-review--pending-jump) c2))
     ;; A different command in between previews again instead of jumping.
     (let ((last-command 'next-line))
       (magit-review-next-thread))
     (should (equal (car (magit-review-test--revision-window-state)) c3))
     ;; Repeating the key jumps down the log (older), skipping the
     ;; unreviewed commit, to the first thread.
     (let ((last-command 'magit-review-next-thread))
       (magit-review-next-thread))
     (should (equal (magit-review-test--revision-window-state) (list c2 "+c1")))
     ;; `{' before the first thread goes back up to c3's last thread.
     (let ((last-command 'magit-review-next-thread))
       (magit-review-previous-thread))
     (should (equal (nth 2 magit-review--pending-jump) c3))
     (let ((last-command 'magit-review-previous-thread))
       (magit-review-previous-thread))
     (should (equal (magit-review-test--revision-window-state) (list c3 "+e2")))
     ;; Scope `needs-reply': resolved threads and c2 (you wrote last)
     ;; are skipped, within and across commits.
     (let ((magit-review-navigation-scope 'needs-reply))
       (goto-char (point-min))
       (magit-review-next-thread)
       (should (equal (cadr (magit-review-test--revision-window-state)) "+e1"))
       (let ((last-command 'magit-reverse)) (magit-review-next-thread))
       (should (equal (nth 2 magit-review--pending-jump) c1))
       (let ((last-command 'magit-review-next-thread)) (magit-review-next-thread))
       (should (equal (magit-review-test--revision-window-state) (list c1 "+b1")))
       (magit-review-next-thread)
       (should (equal (cadr (magit-review-test--revision-window-state)) "+b2"))
       ;; Nothing older is reviewed.
       (let ((last-command 'magit-reverse))
         (should-error (magit-review-next-thread) :type 'user-error)))
     ;; Scope `open' keeps c2 (open) but skips c3's resolved thread.
     (let ((magit-review-navigation-scope 'open))
       (magit-show-commit c3)
       (goto-char (point-max))
       (magit-review-previous-thread)
       (should (equal (cadr (magit-review-test--revision-window-state)) "+e1"))
       (let ((last-command 'magit-reverse)) (magit-review-next-thread))
       (should (equal (nth 2 magit-review--pending-jump) c2)))
     ;; Range buffers stay within the range.
     (magit-diff-range (concat c2 ".." c3))
     (with-current-buffer (magit-get-mode-buffer 'magit-diff-mode)
       (goto-char (point-max))
       (let ((last-command 'magit-review-next-thread))
         (should-error (magit-review-next-thread) :type 'user-error))))
   ;; Cycling the scope.
   (let ((magit-review-navigation-scope 'all))
     (magit-review-cycle-navigation-scope)
     (should (eq magit-review-navigation-scope 'open))
     (magit-review-cycle-navigation-scope)
     (should (eq magit-review-navigation-scope 'needs-reply))
     (magit-review-cycle-navigation-scope)
     (should (eq magit-review-navigation-scope 'all)))))

(defun magit-review-test--overlay-string (regexp)
  "Return the review after-string (with properties) matching REGEXP."
  (cl-some (lambda (ov)
             (let ((s (overlay-get ov 'after-string)))
               (and s (string-match-p regexp s) s)))
           (overlays-in (point-min) (point-max))))

(defun magit-review-test--click (string pos &optional window)
  "Return a mouse-1 event on POS of overlay STRING in WINDOW."
  (list 'mouse-1 (list (or window (selected-window)) (point) '(0 . 0) 0
                       (cons string pos) nil '(0 . 0) nil '(0 . 0) '(1 . 1))))

(ert-deftest magit-review-ui-find-links ()
  (magit-review-test-with-repo
   (magit-review-test-commit "base" "src/a.el" "x\n")
   (let* ((root default-directory)
          (abs (expand-file-name "src/a.el" root))
          (text (concat "See https://example.com/x?y=1. Also [doc](https://ex.org/d) and "
                        "file:///tmp/r.txt, `src/a.el:12`, " abs " and src/missing.el, "
                        "/ssh:host:/etc/passwd, and/or e.g. /"))
          (links (mapcar #'caddr (magit-review--find-links text root))))
     (should (equal links
                    (list '(:url "https://example.com/x?y=1")
                          '(:url "https://ex.org/d")
                          '(:url "file:///tmp/r.txt")
                          (list :file abs :line 12)
                          (list :file abs :line nil)))))))

(ert-deftest magit-review-ui-clickable-overlays ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (let ((id (plist-get (magit-review-test--add
                         '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                         "Details at https://example.com/report and a.txt:3") :id))
         opened)
     (with-current-buffer (magit-review-test--show "HEAD")
       (let* ((s (magit-review-test--overlay-string "example"))
              (url-pos (string-match "https://" s))
              (path-pos (string-match "a\\.txt:3" s))
              (header-pos (string-match (regexp-quote id) s)))
         (should (equal (get-text-property url-pos 'magit-review-link s)
                        '(:url "https://example.com/report")))
         (should (eq (get-text-property url-pos 'keymap s) magit-review-link-map))
         (should (eq (get-text-property url-pos 'mouse-face s) 'highlight))
         (should (equal (get-text-property path-pos 'magit-review-link s)
                        (list :file (expand-file-name "a.txt" default-directory) :line 3)))
         (should (equal (get-text-property header-pos 'magit-review-thread-id s) id))
         (should (eq (lookup-key magit-review-link-map [mouse-1]) #'magit-review-follow-link-at-mouse))
         ;; Clicking a link inside the overlay string opens it.
         (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
           (magit-review-follow-link-at-mouse (magit-review-test--click s url-pos)))
         (should (equal opened "https://example.com/report"))
         ;; Clicking the header opens the thread buffer.
         (magit-review-view-thread-at-mouse
          (magit-review-test--click s header-pos (get-buffer-window (current-buffer))))
         (should (equal (buffer-name (window-buffer (selected-window)))
                        (format "*magit-review: thread %s*" id))))))))

(ert-deftest magit-review-ui-thread-buffer ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (let* ((root default-directory)
          (id (plist-get (magit-review-add-thread
                          root (magit-review-commit-target root "HEAD")
                          '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                          "First: see https://example.com/one" "Claude" '("+TWO"))
                         :id))
          magit-buf view)
     (magit-review-add-reply root id "Second, mine" "Tester")
     (setq magit-buf (magit-review-test--show "HEAD"))
     (with-current-buffer magit-buf
       (magit-review-test--goto "^\\+TWO")
       ;; `; w' from the Magit line defaults to the latest comment.
       (cl-letf (((symbol-function 'completing-read)
                  (lambda (_p _c &optional _pr _m _i _h def) def)))
         (magit-review-copy-comment))
       (should (equal (current-kill 0) "Second, mine"))
       ;; `; o' with one link opens it directly.
       (let (opened)
         (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
           (magit-review-open-link))
         (should (equal opened "https://example.com/one")))
       (setq view (magit-review-view-thread)))
     (with-current-buffer view
       (should magit-review-view-mode)
       (should buffer-read-only)
       (should (eq (window-buffer (selected-window)) view))
       (let ((text (buffer-string)))
         (should (string-match-p (concat "# Thread " id " · open") text))
         (should (string-match-p "```diff\n\\+TWO\n```" text))
         (should (string-match-p "## Claude · " text))
         (should (string-match-p "First: see https://example.com/one" text)))
       ;; Real text: point moves into comments, n/p jump between them.
       (goto-char (point-min))
       (magit-review-view-next-comment)
       (should (looking-at "## Claude"))
       (magit-review-view-next-comment)
       (should (looking-at "## Tester"))
       (magit-review-view-previous-comment)
       (should (looking-at "## Claude"))
       ;; Copy the comment at point, open the link at point.
       (forward-line 2)
       (magit-review-copy-comment)
       (should (equal (current-kill 0) "First: see https://example.com/one"))
       (search-forward "https://")
       (should (get-text-property (point) 'magit-review-link))
       (let (opened)
         (cl-letf (((symbol-function 'browse-url) (lambda (url &rest _) (setq opened url))))
           (magit-review-open-link))
         (should (equal opened "https://example.com/one")))
       ;; Reply from the thread buffer; it refreshes with the new comment.
       (with-current-buffer (magit-review-reply)
         (insert "Third, from the view")
         (magit-review-edit-finish))
       (should (string-match-p "Third, from the view" (buffer-string)))
       ;; An external writer (an agent) is picked up by the poll timer.
       (magit-review-add-reply root id "Fourth, from an agent" "Agent")
       (set-file-times (magit-review-store-dir root) (time-add nil 5))
       (magit-review--poll)
       (should (string-match-p "Fourth, from an agent" (buffer-string)))
       ;; Resolve from the view.
       (magit-review-toggle-resolved)
       (should (string-match-p (concat "# Thread " id " · resolved") (buffer-string)))
       ;; Quit restores the Magit window.
       (magit-review-view-quit))
     (should-not (buffer-live-p view))
     (should (eq (window-buffer (selected-window)) magit-buf)))))

(ert-deftest magit-review-ui-open-link-choices ()
  (magit-review-test-with-magit
   (magit-review-test--setup)
   (magit-review-test--add '(:kind "commit")
                           "Two places: https://a.example/x and a.txt, also https://a.example/x")
   (with-current-buffer (magit-review-test--show "HEAD")
     (goto-char (point-min))
     (let (offered opened)
       (cl-letf (((symbol-function 'completing-read)
                  (lambda (_p cands &rest _) (setq offered (mapcar #'car cands)) (car (last offered))))
                 ((symbol-function 'find-file-other-window) (lambda (f &rest _) (setq opened f))))
         (magit-review-open-link))
       (should (equal offered (list "https://a.example/x"
                                    (abbreviate-file-name (expand-file-name "a.txt" default-directory)))))
       (should (equal opened (expand-file-name "a.txt" default-directory)))))))

(ert-deftest magit-review-ui-live-reload ()
  (magit-review-test-with-magit
   (let ((commit (magit-review-test--setup)))
     (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt" :old nil :new (:start 2 :end 2))
                             (concat "A long agent paragraph " (string-join (make-list 40 "word") " ")))
     (magit-log-setup-buffer (list "main") nil nil)
     (let ((rev (magit-review-test--show "HEAD"))
           (log (magit-get-mode-buffer 'magit-log-mode)))
       ;; Simulate state from an older version of the package.
       (keymap-unset magit-review-buffer-mode-map "}" t)
       (keymap-unset magit-review-view-mode-map "o" t)
       (puthash "stale" '(old . format) magit-review--count-cache)
       (setq magit-review--pending-jump (list rev 'next "deadbeef"))
       (with-current-buffer rev (remove-overlays (point-min) (point-max) 'magit-review t))
       (magit-review-reload)
       (should (eq (keymap-lookup magit-review-buffer-mode-map "}") #'magit-review-next-thread))
       (should (eq (keymap-lookup magit-review-view-mode-map "o") #'magit-review-open-link))
       (should-not (gethash "stale" magit-review--count-cache))
       (should-not magit-review--pending-jump)
       (should (transient-get-suffix 'magit-review-dispatch "v"))
       (should (transient-get-suffix 'magit-review-dispatch "s"))
       ;; Open buffers are re-rendered with the new code.
       (with-current-buffer rev
         (let ((s (magit-review-test--overlay-string "agent paragraph")))
           (should s)
           ;; Prose is still wrapped and the header is clickable.
           (should (> (length (split-string s "\n")) 4))
           (should (equal (get-text-property (string-match "┌" s) 'magit-review-thread-id s)
                          (plist-get (car (magit-review-test-threads)) :id)))))
       (with-current-buffer log
         (should (equal (cdr (car (magit-review-test--after-strings))) " ●1")))
       ;; Scope cycling and navigation still work.
       (let ((magit-review-navigation-scope 'all))
         (magit-review-cycle-navigation-scope)
         (should (eq magit-review-navigation-scope 'open)))
       (with-current-buffer rev
         (goto-char (point-min))
         (magit-review-next-thread)
         (should (looking-at "\\+TWO"))
         (should (equal (plist-get magit-review--target :tip) commit)))))))

(ert-deftest magit-review-ui-external-store-from-emacs-option ()
  (let ((base (file-name-as-directory (make-temp-file "mr-ext" t))))
    (unwind-protect
        (magit-review-test-with-magit
         (let ((process-environment (copy-sequence process-environment))
               (magit-review-store-directory base)
               (commit (magit-review-test--setup)))
           (magit-review-clear-store-cache)
           ;; Re-enable so the option is exported to child processes.
           (magit-review-mode 1)
           (should (equal (getenv "MAGIT_REVIEW_DEFAULT_DIR") base))
           ;; The CLI, started by Emacs, resolves the same external store.
           (let ((store (plist-get (magit-review-test-cli-json "path") :path)))
             (should (string-prefix-p base store))
             (should (equal store (magit-review-store-dir default-directory)))
             (magit-review-test--add '(:kind "line" :path "a.txt" :old_path "a.txt"
                                             :old nil :new (:start 2 :end 2))
                                     "external thread")
             (should (file-exists-p (expand-file-name (concat commit ".json") store)))
             (should-not (file-exists-p (expand-file-name ".review" default-directory)))
             ;; Rendering, live refresh and badges use it.
             (magit-log-setup-buffer (list "main") nil nil)
             (with-current-buffer (magit-get-mode-buffer 'magit-log-mode)
               (should (equal (cdr (car (magit-review-test--after-strings))) " ●1")))
             (with-current-buffer (magit-review-test--show "HEAD")
               (should (string-match-p "external thread" (cdr (car (magit-review-test--after-strings)))))
               (magit-review-test-cli-ok "reply" (plist-get (car (magit-review-test-threads)) :id)
                                         "--author" "Agent" "-m" "agent reply")
               (set-file-times store (time-add nil 5))
               (magit-review--poll)
               (should (string-match-p "agent reply" (cdr (car (magit-review-test--after-strings))))))
             ;; A hook installed from Emacs records the option, and an amend run
             ;; by Magit carries the thread forward inside the external store.
             (let ((magit-review-cli-program magit-review-test-cli))
               (magit-review-install-hook))
             (should (string-match-p "--store-dir"
                                     (with-temp-buffer
                                       (insert-file-contents (magit-review--hook-file default-directory))
                                       (buffer-string))))
             (magit-review-test-write "a.txt" (magit-review-test-lines "zero" "one" "TWO" "three" "four"
                                                                       "five" "six" "seven"))
             (magit-call-git "commit" "-q" "-a" "--amend" "--no-edit")
             (let ((new (magit-rev-parse "HEAD")))
               (should (file-exists-p (expand-file-name (concat new ".json") store)))
               (should-not (file-exists-p (expand-file-name (concat commit ".json") store)))))))
      (delete-directory base t))))

(provide 'magit-review-ui-test)
;;; magit-review-ui-test.el ends here
