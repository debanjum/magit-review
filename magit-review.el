;;; magit-review.el --- Local per-commit code review inside Magit -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Debanjum

;; Author: Debanjum
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1") (magit "4.0") (transient "0.5"))
;; Keywords: git, tools, vc
;; URL: https://github.com/debanjum/magit-review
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

;; magit-review lets you, and coding agents, leave threaded inline
;; review comments on commits and commit ranges, rendered natively in
;; Magit's revision and diff buffers.  Threads are persisted as JSON in
;; a hidden per-repository `.review/' directory and survive amend and
;; rebase.  Agents use the `magit-review' command line tool, which
;; shares `magit-review-core' with this package.
;;
;; Enable with (magit-review-mode 1), then in a revision or range diff
;; buffer press `;' for the review menu, `{' / `}' to move between
;; threads.  M-x magit-review-install-cli puts the command line tool on
;; your PATH (see `magit-review-cli-program').  See the README for
;; details.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'magit)
(require 'magit-diff)
(require 'magit-log)
(require 'transient)
(require 'tabulated-list)
(require 'magit-review-core)

;;;; Options

(defvar magit-review-mode)
(defvar magit-review-buffer-mode)

(defcustom magit-review-author nil
  "Author name for your comments.  If nil, use git's user.name."
  :group 'magit-review
  :type '(choice (const :tag "git user.name" nil) string))

(defcustom magit-review-show-resolved 'collapsed
  "How resolved threads are shown in diff buffers."
  :group 'magit-review
  :type '(choice (const :tag "Expanded" t)
                 (const :tag "Collapsed to one line" collapsed)
                 (const :tag "Hidden" nil)))

(defcustom magit-review-log-counts t
  "Whether to show open thread counts on commits in log and status buffers."
  :group 'magit-review
  :type 'boolean)

(defcustom magit-review-auto-reanchor t
  "Whether to detect amended/rebased commits and carry threads forward.
This runs whenever HEAD changes and is a fallback for repositories
without the post-rewrite hook (see `magit-review-install-hook')."
  :group 'magit-review
  :type 'boolean)

(defcustom magit-review-poll-interval 1.0
  "Seconds between checks of the review store for external changes.
Threads written by agents show up in visible buffers within this
delay.  Set to nil to disable live refresh."
  :group 'magit-review
  :type '(choice (const :tag "Disabled" nil) number))

(defcustom magit-review-indent 2
  "Number of columns to indent inline threads."
  :group 'magit-review
  :type 'natnum)

(defcustom magit-review-wrap-width 'window
  "How to wrap long comment lines in inline threads.
`window' wraps prose to fit the window.  An integer N wraps to at
most N columns (including the thread's indentation), and never wider
than the window.  nil disables wrapping.  Code blocks (fenced or
indented) and Markdown tables are never wrapped."
  :group 'magit-review
  :type '(choice (const :tag "Fit the window" window)
                 (natnum :tag "At most N columns")
                 (const :tag "Don't wrap" nil)))

(defcustom magit-review-navigation-scope 'all
  "Which threads `{' and `}' visit, within a commit and across commits.
`all' visits every thread, including resolved ones (they are collapsed
and quick to pass); `open' only open threads; `needs-reply' only open
threads whose latest comment is not yours.  Cycle it with
`magit-review-cycle-navigation-scope' (`; s')."
  :group 'magit-review
  :type '(choice (const :tag "All threads" all)
                 (const :tag "Open threads" open)
                 (const :tag "Open threads awaiting your reply" needs-reply)))

(defcustom magit-review-edit-major-mode nil
  "Major mode for comment editing buffers.
If nil, use `markdown-mode' when available, else `text-mode'."
  :group 'magit-review
  :type '(choice (const :tag "Automatic" nil) function))

(defcustom magit-review-cli-program "~/.local/bin/magit-review"
  "Where the magit-review CLI is installed.
`magit-review-install-cli' writes it here, and git hooks from
`magit-review-install-hook' run it.  Agents find it if its directory
is on their PATH."
  :group 'magit-review
  :type 'file)

;;;; Faces

(defface magit-review-border '((t :inherit shadow))
  "Face for thread borders."
  :group 'magit-review)

(defface magit-review-header '((t :inherit magit-section-secondary-heading))
  "Face for thread header lines."
  :group 'magit-review)

(defface magit-review-author '((t :inherit (font-lock-keyword-face bold)))
  "Face for your own author names."
  :group 'magit-review)

(defface magit-review-author-other '((t :inherit (font-lock-function-name-face bold)))
  "Face for other authors (agents, colleagues)."
  :group 'magit-review)

(defface magit-review-timestamp '((t :inherit shadow))
  "Face for timestamps."
  :group 'magit-review)

(defface magit-review-open '((t :inherit warning))
  "Face for open thread markers."
  :group 'magit-review)

(defface magit-review-resolved '((t :inherit success))
  "Face for resolved thread markers."
  :group 'magit-review)

(defface magit-review-outdated '((t :inherit (font-lock-warning-face italic)))
  "Face for outdated markers."
  :group 'magit-review)

(defface magit-review-snippet '((t :inherit (shadow italic)))
  "Face for the original code of outdated threads."
  :group 'magit-review)

(defface magit-review-fringe '((t :inherit warning))
  "Face for fringe markers on commented lines."
  :group 'magit-review)

(defface magit-review-count '((t :inherit (warning bold)))
  "Face for counts of open threads awaiting your reply."
  :group 'magit-review)

(defface magit-review-count-waiting '((t :inherit shadow))
  "Face for counts of open threads where you wrote last."
  :group 'magit-review)

(when (fboundp 'define-fringe-bitmap)
  (define-fringe-bitmap 'magit-review-fringe-bitmap
    [#b00111100] nil nil '(top t)))

;;;; Buffer state

(defvar-local magit-review--root nil
  "Repository toplevel of the current Magit buffer.")

(defvar-local magit-review--target nil
  "Review target shown in the current buffer, or nil.")

(defvar-local magit-review--merge nil
  "Non-nil if the current revision is a merge (combined diff).")

(defvar-local magit-review-view--id nil
  "Id of the thread shown in a thread buffer.")

(defvar-local magit-review--threads nil
  "Threads rendered in the current buffer.")

(defvar-local magit-review--placements nil
  "Thread placements of the last render.
A list of plists (:ids :beg :end :pos :type).")

(defvar-local magit-review--rendered-stamp nil
  "Store modification time at the last render.")

(defvar-local magit-review--hidden nil
  "Non-nil if threads are hidden in this buffer.")

(defvar-local magit-review--rendered-width nil
  "Body width used by the last render, to re-wrap on window resize.")

(defvar-local magit-review--expanded nil
  "Alist of (THREAD-ID . EXPANDED) overriding the default visibility.")

(defun magit-review--me ()
  "Return the author name for your comments."
  (or magit-review-author
      (and magit-review--root (magit-review--git-string magit-review--root "config" "user.name"))
      user-full-name
      (user-login-name)))

;;;; Targets and buffer scanning

(defun magit-review--compute-target ()
  "Return the review target of the current Magit buffer, or nil."
  (condition-case nil
      (pcase major-mode
        ('magit-revision-mode
         (when-let* ((rev (or magit-buffer-revision-oid
                              (and magit-buffer-revision
                                   (magit-review--rev-parse magit-review--root
                                                            magit-buffer-revision)))))
           (magit-review-commit-target magit-review--root rev)))
        ('magit-diff-mode
         (when (and magit-buffer-diff-range
                    (not (equal magit-buffer-diff-typearg "--no-index"))
                    (string-match-p "\\.\\.\\|\\^-" magit-buffer-diff-range))
           (magit-review-resolve-target magit-review--root magit-buffer-diff-range))))
    (error nil)))

(defun magit-review--scan-hunk (hunk reverse)
  "Return line entries (BOL KIND OLD NEW) of HUNK section.
If REVERSE, the diff was produced with -R."
  (when-let* (((not (oref hunk combined)))
              (from (oref hunk from-range))
              (to (oref hunk to-range))
              (content (oref hunk content)))
    (let ((f (car from)) (tt (car to)) (end (oref hunk end)) lines)
      (save-excursion
        (goto-char content)
        (while (< (point) end)
          (let ((bol (point)))
            (pcase (char-after)
              (?+ (push (if reverse (list bol ?- tt nil) (list bol ?+ nil tt)) lines)
                  (cl-incf tt))
              (?- (push (if reverse (list bol ?+ nil f) (list bol ?- f nil)) lines)
                  (cl-incf f))
              (?\s (push (if reverse (list bol ?\s tt f) (list bol ?\s f tt)) lines)
                   (cl-incf f) (cl-incf tt))))
          (forward-line 1)))
      (nreverse lines))))

(defun magit-review--scan ()
  "Scan the current diff buffer.
Return a plist (:files FILES :commit-pos POS), where each file is a
plist (:path :old-path :section :lines)."
  (let ((reverse (member "-R" magit-buffer-diff-args))
        files commit-pos message-end)
    (magit-map-sections
     (lambda (s)
       (pcase (oref s type)
         ;; With --stat, each diffstat row is also a `file' section.
         ((and 'file (guard (not (magit-section-match '(diffstat) (oref s parent)))))
          (setq commit-pos (min (or commit-pos most-positive-fixnum) (oref s start)))
          (push (list :path (oref s value)
                      :old-path (or (oref s source) (oref s value))
                      :section s
                      :lines (cl-loop for h in (oref s children)
                                      when (eq (oref h type) 'hunk)
                                      append (magit-review--scan-hunk h reverse)))
                files))
         ('diffstat
          (setq commit-pos (min (or commit-pos most-positive-fixnum) (oref s start))))
         ('commit-message (setq message-end (oref s end))))))
    (list :files (nreverse files)
          :commit-pos (or commit-pos message-end (point-max)))))

(defun magit-review--scan-file (scan path)
  "Return the file entry of SCAN for PATH."
  (let ((files (plist-get scan :files)))
    (or (cl-find path files :key (lambda (f) (plist-get f :path)) :test #'equal)
        (cl-find path files :key (lambda (f) (plist-get f :old-path)) :test #'equal))))

(defun magit-review--line-plist (entry)
  "Convert scan ENTRY to a parsed diff line plist."
  (pcase-let ((`(,bol ,kind ,old ,new) entry))
    (list :kind kind :old old :new new
          :text (save-excursion
                  (goto-char bol)
                  (buffer-substring-no-properties (min (1+ bol) (pos-eol)) (pos-eol))))))

;;;; Links

(defconst magit-review--url-re
  "\\(?:https?\\|file\\)://[^][ \t\n<>\"'`(){}|]+"
  "Regexp matching URLs in comments.")

(defconst magit-review--token-re "[^][ \t\n<>\"'`(){}|*]+"
  "Regexp matching candidate file path tokens in comments.")

(defun magit-review--path-target (token root)
  "Return a link target if TOKEN names an existing local file.
Relative paths are resolved against ROOT.  A trailing :LINE[:COL] is
kept as the line to visit."
  (let ((line nil))
    (when (string-match "\\`\\(.+?\\):\\([0-9]+\\)\\(?::[0-9]+\\)?\\'" token)
      (setq line (string-to-number (match-string 2 token))
            token (match-string 1 token)))
    (when (and (< (length token) 400)
               (string-match-p "[^/.~]" token)
               (not (string-prefix-p "//" token))
               (or (string-match-p "\\`\\(?:~/\\|/\\|\\.\\.?/\\)" token)
                   (string-search "/" token)
                   (string-match-p "\\.[[:alnum:]]+\\'" token))
               (not (file-remote-p token)))
      (let ((file (expand-file-name token (or root default-directory))))
        (when (and (not (file-remote-p file)) (file-exists-p file))
          (list :file file :line line))))))

(defun magit-review--find-links (text root)
  "Return (BEG END TARGET) for URLs and existing file paths in TEXT.
TARGET is (:url URL) or (:file FILE :line LINE); relative paths are
resolved against ROOT."
  (let (links)
    (save-match-data
      (let ((start 0))
        (while (string-match magit-review--url-re text start)
          (let* ((beg (match-beginning 0))
                 (url (replace-regexp-in-string "[.,;:!?]+\\'" "" (match-string 0 text))))
            (push (list beg (+ beg (length url)) (list :url url)) links)
            (setq start (match-end 0)))))
      (let ((start 0))
        (while (string-match magit-review--token-re text start)
          (let* ((beg (match-beginning 0))
                 (raw (match-string 0 text))
                 (token (replace-regexp-in-string "[.,;:!?]+\\'" "" raw)))
            (setq start (match-end 0))
            (unless (or (string-search "://" raw)
                        (cl-some (lambda (l) (and (< beg (nth 1 l)) (> (+ beg (length token)) (car l))))
                                 links))
              (when-let* ((target (magit-review--path-target token root)))
                (push (list beg (+ beg (length token)) target) links)))))))
    (sort links (lambda (a b) (< (car a) (car b))))))

(defun magit-review--link-label (target)
  "Return a human label for link TARGET."
  (pcase target
    (`(:url ,url) url)
    (`(:file ,file :line ,line)
     (concat (abbreviate-file-name file) (if line (format ":%d" line) "")))))

(defun magit-review--open-target (target)
  "Open link TARGET: URLs in a browser, files (and file:// URLs) in Emacs."
  (pcase target
    (`(:url ,url)
     (if (string-prefix-p "file://" url)
         (find-file-other-window (url-unhex-string (string-remove-prefix "file://" url)))
       (browse-url url)))
    (`(:file ,file :line ,line)
     (find-file-other-window file)
     (when line
       (goto-char (point-min))
       (forward-line (1- line))))))

(defvar magit-review-link-map (make-sparse-keymap)
  "Keymap on links in threads, inline and in thread buffers.")

(defvar magit-review-header-map (make-sparse-keymap)
  "Keymap on inline thread headers.")

(defun magit-review--event-property (event prop)
  "Return text property PROP where mouse EVENT happened.
Works for overlay strings as well as buffer text."
  (let* ((posn (event-start event))
         (str (posn-string posn)))
    (or (and (consp str) (stringp (car str)) (cdr str)
             (get-text-property (cdr str) prop (car str)))
        (and (posn-point posn) (windowp (posn-window posn))
             (with-current-buffer (window-buffer (posn-window posn))
               (get-text-property (posn-point posn) prop))))))

(defun magit-review-follow-link-at-mouse (event)
  "Open the URL or file path clicked with EVENT."
  (interactive "e")
  (if-let* ((target (magit-review--event-property event 'magit-review-link)))
      (magit-review--open-target target)
    (user-error "No link here")))

(defun magit-review-follow-link-at-point ()
  "Open the URL or file path at point."
  (interactive)
  (if-let* ((target (get-text-property (point) 'magit-review-link)))
      (magit-review--open-target target)
    (user-error "No link at point")))

(defun magit-review--linkify (text root)
  "Return TEXT with URLs and existing paths made clickable.
Relative paths are resolved against ROOT."
  (let ((links (magit-review--find-links text root)))
    (if (null links)
        text
      (let ((s (copy-sequence text)))
        (pcase-dolist (`(,beg ,end ,target) links)
          (add-face-text-property beg end 'link nil s)
          (add-text-properties
           beg end
           (list 'magit-review-link target
                 'mouse-face 'highlight
                 'follow-link t
                 'keymap magit-review-link-map
                 'help-echo (concat "mouse-1: open " (magit-review--link-label target)))
           s))
        s))))

(defun magit-review--clickable-header (text id)
  "Make TEXT, the header of thread ID, open the thread buffer on click."
  (add-text-properties 0 (length text)
                       (list 'magit-review-thread-id id
                             'mouse-face 'highlight
                             'keymap magit-review-header-map
                             'help-echo "mouse-1: view this thread in a buffer")
                       text)
  text)

;;;; Rendering

(defun magit-review--author-face (author)
  "Return the face for AUTHOR."
  (if (equal author (magit-review--me)) 'magit-review-author 'magit-review-author-other))

(defun magit-review--expanded-p (thread)
  "Return non-nil if THREAD should be shown expanded."
  (let ((cell (assoc (plist-get thread :id) magit-review--expanded)))
    (if cell (cdr cell)
      (or (magit-review-open-p thread) (eq magit-review-show-resolved t)))))

(defun magit-review--first-line (s width)
  "Return the first line of S truncated to WIDTH."
  (truncate-string-to-width (car (split-string (or s "") "\n")) width nil nil "…"))

(defconst magit-review--list-item-re
  "\\`[ \t]*\\(?:[-*+]\\|[0-9]+[.)]\\)[ \t]+"
  "Regexp matching the indentation and marker of a Markdown list item.")

(defun magit-review--table-row-p (line)
  "Return non-nil if LINE looks like a Markdown table row."
  (or (string-match-p "\\`[ \t]*|" line)
      (string-match-p "\\`[ \t]*:?-+:?[ \t]*|" line)
      (>= (cl-count ?| line) 2)))

(defun magit-review--wrap-line (line width)
  "Wrap prose LINE to WIDTH columns, returning a list of lines.
Leading indentation is kept, list items get a hanging indent and
blockquote markers are repeated.  Words longer than WIDTH, such as
URLs, are never broken."
  (if (<= (string-width line) width)
      (list line)
    (let* ((quote (and (string-match "\\`[ \t]*\\(?:>[ \t]?\\)+" line) (match-string 0 line)))
           (item (and (not quote) (string-match magit-review--list-item-re line)
                      (match-string 0 line)))
           (prefix (or quote item (progn (string-match "\\`[ \t]*" line) (match-string 0 line))))
           (cont (cond (quote quote)
                       (item (make-string (string-width item) ?\s))
                       (t prefix)))
           (cont (if (> (string-width cont) (/ width 2)) "" cont))
           (words (split-string (substring line (length prefix)) "[ \t]+" t))
           (cur prefix) (has-word nil) out)
      (dolist (w words)
        (if (and has-word (> (+ (string-width cur) 1 (string-width w)) width))
            (progn (push cur out)
                   (setq cur (concat cont w)))
          (setq cur (concat cur (if has-word " " "") w)))
        (setq has-word t))
      (nreverse (cons cur out)))))

(defun magit-review--wrap-body (body width)
  "Return the lines of comment BODY with prose wrapped to WIDTH columns.
Fenced code blocks, indented code blocks and table rows are kept
verbatim.  Explicit line breaks are always preserved."
  (let ((fence nil) (prev-blank t) (prev-code nil) out)
    (dolist (line (split-string (or body "") "\n"))
      (let ((code nil))
        (cond
         (fence
          (push line out)
          (when (string-match-p (concat "\\`[ \t]*" (regexp-quote fence)) line)
            (setq fence nil)))
         ((string-match "\\`[ \t]*\\(```+\\|~~~+\\)" line)
          (setq fence (match-string 1 line))
          (push line out))
         ((and (string-match-p "\\`\\(?:    \\|\t\\)" line)
               (or prev-blank prev-code)
               (not (string-match-p magit-review--list-item-re line)))
          (setq code t)
          (push line out))
         ((or (null width) (magit-review--table-row-p line))
          (push line out))
         (t (setq out (append (reverse (magit-review--wrap-line line width)) out))))
        (setq prev-code code
              prev-blank (string-blank-p line))))
    (nreverse out)))

(defun magit-review--body-width ()
  "Return the column width available for comment text, or nil."
  (when magit-review-wrap-width
    (let* ((win (get-buffer-window (current-buffer) t))
           (avail (if win (1- (window-max-chars-per-line win)) 79))
           (limit (if (integerp magit-review-wrap-width)
                      (min magit-review-wrap-width avail)
                    avail)))
      ;; Rows are: indentation, "│ ", two spaces, then the text.
      (max 20 (- limit magit-review-indent 4)))))

(defun magit-review--thread-rows (thread &optional note)
  "Return display rows (strings) for THREAD, with placement NOTE."
  (let* ((ind (make-string magit-review-indent ?\s))
         (bar (propertize "│ " 'face 'magit-review-border))
         (open (magit-review-open-p thread))
         (comments (plist-get thread :comments))
         (status (if open
                     (propertize "● open" 'face 'magit-review-open)
                   (propertize "✓ resolved" 'face 'magit-review-resolved)))
         (outdated (and (plist-get thread :outdated)
                        (propertize " · outdated" 'face 'magit-review-outdated)))
         (id (propertize (plist-get thread :id) 'face 'magit-review-timestamp)))
    (if (not (magit-review--expanded-p thread))
        (let ((c (car comments)))
          (list (concat ind
                        (magit-review--clickable-header
                         (concat (propertize "── " 'face 'magit-review-border) status outdated " · " id)
                         (plist-get thread :id))
                        " · "
                        (propertize (or (plist-get c :author) "?")
                                    'face (magit-review--author-face (plist-get c :author)))
                        ": " (magit-review--first-line (plist-get c :body) 60)
                        (if (cdr comments)
                            (propertize (format " (+%d)" (1- (length comments)))
                                        'face 'magit-review-timestamp)
                          ""))))
      (append
       (list (concat ind
                     (magit-review--clickable-header
                      (concat (propertize "┌─ " 'face 'magit-review-border) status outdated
                              " · " id
                              (if note (propertize (concat " · " note) 'face 'magit-review-timestamp) ""))
                      (plist-get thread :id))))
       (when (and (plist-get thread :outdated) (plist-get thread :snippet))
         (cons (concat ind bar (propertize "originally:" 'face 'magit-review-snippet))
               (mapcar (lambda (l) (concat ind bar (propertize (concat "  " l) 'face 'magit-review-snippet)))
                       (plist-get thread :snippet))))
       (cl-loop for c in comments
                append
                (cons (concat ind bar
                              (propertize (or (plist-get c :author) "?")
                                          'face (magit-review--author-face (plist-get c :author)))
                              (propertize (concat " · " (magit-review-format-age (plist-get c :created_at))
                                                  (if (plist-get c :edited_at) " (edited)" ""))
                                          'face 'magit-review-timestamp))
                      (mapcar (lambda (l)
                                (concat ind bar "  " (magit-review--linkify l magit-review--root)))
                              (magit-review--wrap-body (plist-get c :body)
                                                       magit-review--rendered-width))))
       (list (concat ind (propertize "└─" 'face 'magit-review-border)))))))

(defun magit-review--eol-string (rows)
  "Return an after-string displaying ROWS below the current line."
  (let ((s (concat "\n" (string-join rows "\n")
                   ;; Cover the diff line's extended background on the
                   ;; last row, which ends with the buffer's newline.
                   (propertize " " 'display
                               (if (display-graphic-p) '(space :align-to right)
                                 '(space :align-to (- right 1)))))))
    (put-text-property 0 1 'cursor t s)
    s))

(defun magit-review--overlay (beg end &rest props)
  "Make a magit-review overlay from BEG to END with PROPS."
  (let ((ov (make-overlay beg end nil t nil)))
    (overlay-put ov 'magit-review t)
    (while props
      (overlay-put ov (pop props) (pop props)))
    ov))

(defun magit-review--fringe (bol)
  "Mark the line at BOL in the fringe."
  (save-excursion
    (goto-char bol)
    (magit-review--overlay
     bol (pos-eol)
     'before-string (propertize "!" 'display
                                (list 'left-fringe
                                      (if (fboundp 'define-fringe-bitmap)
                                          'magit-review-fringe-bitmap
                                        'vertical-bar)
                                      'magit-review-fringe)))))

(defun magit-review--place (thread scan)
  "Return the placement (TYPE BOLS NOTE FILE) of THREAD in SCAN."
  (let* ((anchor (plist-get thread :anchor))
         (kind (plist-get anchor :kind))
         (file (and (member kind '("line" "file"))
                    (magit-review--scan-file scan (plist-get anchor :path)))))
    (cond
     ((equal kind "commit") (list 'commit nil nil nil))
     ((and (equal kind "line") file (not magit-review--merge))
      (let ((bols (cl-loop for e in (plist-get file :lines)
                           when (magit-review-line-in-anchor-p
                                 anchor (nth 1 e) (nth 2 e) (nth 3 e))
                           collect (car e))))
        (if bols
            (list 'line bols nil file)
          (list 'file nil (concat (magit-review-anchor-label anchor) ", not in diff") file))))
     (file (list 'file nil (and (equal kind "line") (magit-review-anchor-label anchor)) file))
     (t (list 'commit nil (magit-review-anchor-label anchor) nil)))))

(defun magit-review--summary-row (threads)
  "Return a summary row for THREADS."
  (let ((open (cl-count-if #'magit-review-open-p threads))
        (outdated (cl-count-if (lambda (th) (and (magit-review-open-p th) (plist-get th :outdated)))
                               threads)))
    (concat (propertize "Review: " 'face 'magit-review-header)
            (propertize (format "%d open" open) 'face 'magit-review-open)
            (format ", %d resolved" (- (length threads) open))
            (if (> outdated 0)
                (propertize (format ", %d outdated" outdated) 'face 'magit-review-outdated)
              "")
            (propertize "   (; review menu, { } move between threads)" 'face 'magit-review-timestamp))))

(defun magit-review--store-stamp (root)
  "Return a stamp identifying the current state of ROOT's store."
  (file-attribute-modification-time
   (file-attributes (magit-review-store-dir root))))

(defun magit-review--render ()
  "Render review threads into the current revision or diff buffer."
  (remove-overlays (point-min) (point-max) 'magit-review t)
  (setq magit-review--placements nil
        magit-review--threads nil)
  (setq magit-review--rendered-width (magit-review--body-width))
  (when (and magit-review--root magit-review--target)
    (setq magit-review--rendered-stamp (magit-review--store-stamp magit-review--root))
    (let* ((review (condition-case err
                       (magit-review-read magit-review--root
                                          (magit-review-target-key magit-review--target))
                     (magit-review-error (message "%s" (error-message-string err)) nil)))
           (threads (cl-remove-if
                     (lambda (th) (and (not (magit-review-open-p th))
                                       (null magit-review-show-resolved)
                                       (not (cdr (assoc (plist-get th :id) magit-review--expanded)))))
                     (plist-get review :threads))))
      (setq magit-review--threads threads)
      (when threads
        (let ((scan (magit-review--scan))
              (by-pos (make-hash-table :test #'equal))
              commit-rows)
          (dolist (th threads)
            (pcase-let ((`(,type ,bols ,note ,file) (magit-review--place th scan)))
              (pcase type
                ('commit
                 (push (list th note) commit-rows))
                ('file
                 (let ((start (oref (plist-get file :section) start)))
                   (push (list th note) (gethash (list 'file start) by-pos))))
                ('line
                 (let ((last (car (last bols))))
                   (dolist (b bols) (magit-review--fringe b))
                   (push (list th nil (car bols)) (gethash (list 'line last) by-pos)))))))
          ;; Line and file threads, displayed below their line.
          (maphash
           (lambda (k entries)
             (pcase-let* ((`(,type ,pos) k)
                          (entries (nreverse entries))
                          (ids (mapcar (lambda (e) (plist-get (car e) :id)) entries))
                          (eol (save-excursion (goto-char pos) (pos-eol)))
                          (beg (if (eq type 'line)
                                   (apply #'min pos (mapcar (lambda (e) (or (nth 2 e) pos)) entries))
                                 pos)))
               (push (list :ids ids :beg beg :end eol :pos pos :type type)
                     magit-review--placements)
               (magit-review--overlay
                pos eol
                'magit-review-ids ids
                'after-string
                (if magit-review--hidden
                    (propertize (format "  [%d thread%s]" (length ids) (if (cdr ids) "s" ""))
                                'face 'magit-review-count)
                  (magit-review--eol-string
                   (cl-loop for (th note) in entries
                            append (magit-review--thread-rows th note)))))))
           by-pos)
          ;; Commit-level threads and the summary, above the diff.
          (let ((pos (plist-get scan :commit-pos))
                (commit-threads (mapcar #'car (nreverse commit-rows))))
            (push (list :ids (mapcar (lambda (th) (plist-get th :id)) commit-threads)
                        :beg (point-min) :end (max (point-min) (1- pos)) :pos pos :type 'commit)
                  magit-review--placements)
            (magit-review--overlay
             pos pos
             'before-string
             (concat (magit-review--summary-row threads) "\n"
                     (if magit-review--hidden ""
                       (mapconcat (lambda (row) (concat row "\n"))
                                  (cl-loop for (th note) in (reverse commit-rows)
                                           append (magit-review--thread-rows th note))
                                  "")))))
          (setq magit-review--placements
                (sort magit-review--placements
                      (lambda (a b) (< (plist-get a :pos) (plist-get b :pos))))))))))

;;;; Log counts

(defvar magit-review--count-cache (make-hash-table :test #'equal)
  "Cache of FILE -> ((MTIME ME) . COUNTS).")

(defun magit-review--thread-counts (threads me)
  "Return (AWAITING WAITING RESOLVED) counts of THREADS for author ME.
AWAITING are open threads whose latest comment is not by ME (the
`--needs-reply' rule), WAITING are open threads where ME wrote last."
  (let ((open (cl-remove-if-not #'magit-review-open-p threads)))
    (list (cl-count-if (lambda (th) (magit-review-awaiting-reply-p th me)) open)
          (cl-count-if-not (lambda (th) (magit-review-awaiting-reply-p th me)) open)
          (- (length threads) (length open)))))

(defun magit-review--badge (counts)
  "Return the badge string for COUNTS (AWAITING WAITING RESOLVED).
`●N' marks threads awaiting your reply, `○M' threads waiting on
others, and `✓' a review whose threads are all resolved."
  (pcase-let ((`(,awaiting ,waiting ,resolved) counts))
    (cond
     ((> (+ awaiting waiting) 0)
      (string-join
       (delq nil (list (and (> awaiting 0)
                            (propertize (format "●%d" awaiting) 'face 'magit-review-count))
                       (and (> waiting 0)
                            (propertize (format "○%d" waiting) 'face 'magit-review-count-waiting))))
       " "))
     ((> resolved 0) (propertize "✓" 'face 'magit-review-resolved))
     (t ""))))

(defun magit-review--badge-help (counts)
  "Return a description of COUNTS for `help-echo'."
  (pcase-let ((`(,awaiting ,waiting ,resolved) counts))
    (format "Review: %d open awaiting your reply, %d open waiting on others, %d resolved"
            awaiting waiting resolved)))

(defun magit-review--counts (root)
  "Return a hash table of ROOT's reviews by 7-char commit prefix.
Values are entries (KEY . COUNTS).  COUNTS is
\(AWAITING WAITING RESOLVED), see `magit-review--thread-counts'."
  (let ((table (make-hash-table :test #'equal))
        (me (magit-review--me)))
    (dolist (key (magit-review-list-keys root))
      (unless (string-search ".." key)
        (let* ((file (magit-review--key-file root key))
               (mtime (file-attribute-modification-time (file-attributes file)))
               (cached (gethash file magit-review--count-cache))
               (counts (if (and cached (equal (car cached) (list mtime me)))
                           (cdr cached)
                         (let ((c (magit-review--thread-counts
                                   (plist-get (ignore-errors (magit-review-read root key))
                                              :threads)
                                   me)))
                           (puthash file (cons (list mtime me) c) magit-review--count-cache)
                           c))))
          (push (cons key counts) (gethash (substring key 0 7) table)))))
    table))

(defun magit-review--render-log ()
  "Show review badges on commit lines of the current buffer."
  (remove-overlays (point-min) (point-max) 'magit-review t)
  (when (and magit-review-log-counts magit-review--root
             (file-directory-p (magit-review-store-dir magit-review--root)))
    (setq magit-review--rendered-stamp (magit-review--store-stamp magit-review--root))
    (let ((table (magit-review--counts magit-review--root)))
      (when (> (hash-table-count table) 0)
        (magit-map-sections
         (lambda (s)
           (when (eq (oref s type) 'commit)
             (let* ((value (oref s value))
                    (entry (and (stringp value) (>= (length value) 7)
                                (cl-find-if (lambda (e) (string-prefix-p value (car e)))
                                            (gethash (substring value 0 7) table))))
                    (badge (and entry (magit-review--badge (cdr entry)))))
               (when (and badge (not (string-empty-p badge)))
                 (save-excursion
                   (goto-char (oref s start))
                   (when (search-forward value (pos-eol) t)
                     (magit-review--overlay
                      (match-beginning 0) (point)
                      'help-echo (magit-review--badge-help (cdr entry))
                      'after-string (concat " " badge)))))))))))))

;;;; Refresh integration

(defvar magit-review--heads (make-hash-table :test #'equal)
  "Last HEAD seen per repository, for automatic re-anchoring.")

(defun magit-review--maybe-reanchor (root)
  "Carry threads in ROOT forward if HEAD changed and commits were rewritten."
  (when (and magit-review-auto-reanchor
             (file-directory-p (magit-review-store-dir root)))
    (let ((head (magit-rev-parse "HEAD")))
      (unless (equal head (gethash root magit-review--heads))
        (puthash root head magit-review--heads)
        (condition-case err
            (when-let* ((pairs (magit-review-detect-rewrites root))
                        (results (magit-review-apply-rewrites root pairs)))
              (message "magit-review: carried threads of %d rewritten commit%s forward"
                       (length results) (if (cdr results) "s" "")))
          (error (message "magit-review: re-anchoring failed: %s"
                          (error-message-string err))))))))

(defvar magit-review--exported-default nil
  "Value of $MAGIT_REVIEW_DEFAULT_DIR set by `magit-review--export-store-default'.")

(defun magit-review--export-store-default ()
  "Pass `magit-review-store-directory' to processes started by Emacs.
Git hooks run by Magit, and agents started inside Emacs, then resolve
the same store as Emacs even though they cannot read the option."
  (let* ((v magit-review-store-directory)
         (value (cond ((null v) nil)
                      ((magit-review--in-repo-setting-p v) "in-repo")
                      (t (expand-file-name v)))))
    (cond
     (value
      (setenv "MAGIT_REVIEW_DEFAULT_DIR" value)
      (setq magit-review--exported-default value))
     ((and magit-review--exported-default
           (equal (getenv "MAGIT_REVIEW_DEFAULT_DIR") magit-review--exported-default))
      (setenv "MAGIT_REVIEW_DEFAULT_DIR" nil)
      (setq magit-review--exported-default nil)))))

(defun magit-review--refresh-buffer ()
  "Update review state of the current Magit buffer after a refresh.
Errors are reported but never propagate, so a broken review file or
git failure cannot break Magit's own refresh."
  (when (and magit-review-mode
             (derived-mode-p 'magit-revision-mode 'magit-diff-mode
                             'magit-log-mode 'magit-status-mode))
    (condition-case err
        (progn
          (setq magit-review--root (magit-toplevel))
          (when magit-review--root
            ;; Pick up changed git config or options on every refresh.
            (magit-review--export-store-default)
            (magit-review-clear-store-cache magit-review--root)
            (magit-review--maybe-reanchor magit-review--root)
            (cond
             ((derived-mode-p 'magit-revision-mode 'magit-diff-mode)
              (setq magit-review--target (magit-review--compute-target))
              (setq magit-review--merge
                    (and magit-review--target
                         (equal (plist-get magit-review--target :type) "commit")
                         (cdr (magit-review--parents magit-review--root
                                                     (plist-get magit-review--target :tip)))))
              (unless magit-review-buffer-mode (magit-review-buffer-mode 1))
              (magit-review--render))
             ((derived-mode-p 'magit-log-mode 'magit-status-mode)
              (magit-review--render-log)))))
      (error (message "magit-review: %s" (error-message-string err))))))

(defun magit-review--rerender (buffer)
  "Re-render review overlays in BUFFER without a Magit refresh."
  (with-current-buffer buffer
    (cond ((derived-mode-p 'magit-revision-mode 'magit-diff-mode) (magit-review--render))
          ((derived-mode-p 'magit-log-mode 'magit-status-mode) (magit-review--render-log))
          ((derived-mode-p 'magit-review-list-mode)
           (setq magit-review--rendered-stamp (magit-review--store-stamp magit-review--root))
           (revert-buffer))
          (magit-review-view--id (magit-review--view-render)))))

(defun magit-review--repo-buffers (root)
  "Return live Magit buffers showing reviews of ROOT."
  (cl-remove-if-not (lambda (b) (equal (buffer-local-value 'magit-review--root b) root))
                    (buffer-list)))

(defun magit-review--refresh-repo (root)
  "Re-render all buffers of ROOT."
  (dolist (buf (magit-review--repo-buffers root))
    (magit-review--rerender buf)))

(defvar magit-review--timer nil "Timer polling for external changes.")

(defun magit-review--poll ()
  "Re-render visible buffers whose review store changed on disk."
  (let ((stamps (make-hash-table :test #'equal)))
    (dolist (frame (frame-list))
      (dolist (win (window-list frame 'no-mini))
        (let ((buf (window-buffer win)))
          (when-let* ((root (buffer-local-value 'magit-review--root buf)))
            (let ((stamp (with-memoization (gethash root stamps)
                           (magit-review--store-stamp root))))
              (unless (equal stamp (buffer-local-value 'magit-review--rendered-stamp buf))
                (condition-case err
                    (magit-review--rerender buf)
                  (error (message "magit-review: %s" (error-message-string err))))))))))))

;;;; Modes

(defvar magit-review-buffer-mode-map (make-sparse-keymap)
  "Keymap active in Magit buffers showing reviews.")

(define-minor-mode magit-review-buffer-mode
  "Show and edit review threads in a Magit revision or diff buffer.
\\{magit-review-buffer-mode-map}"
  :lighter nil
  :keymap magit-review-buffer-mode-map
  (if magit-review-buffer-mode
      (add-hook 'window-size-change-functions #'magit-review--on-resize nil t)
    (remove-hook 'window-size-change-functions #'magit-review--on-resize t)
    (remove-overlays (point-min) (point-max) 'magit-review t)))

(defun magit-review--on-resize (window)
  "Re-wrap threads in WINDOW's buffer if the available width changed."
  (with-current-buffer (window-buffer window)
    (when (and magit-review-buffer-mode magit-review--target
               (not (equal (magit-review--body-width) magit-review--rendered-width)))
      (magit-review--render))))

;;;###autoload
(define-minor-mode magit-review-mode
  "Global mode rendering review threads in Magit buffers.
Threads appear inline in `magit-revision-mode' and `magit-diff-mode'
buffers, and open thread counts on commits in log and status buffers."
  :global t
  :group 'magit-review
  (when magit-review--timer
    (cancel-timer magit-review--timer)
    (setq magit-review--timer nil))
  (if magit-review-mode
      (progn
        (magit-review--export-store-default)
        (add-hook 'magit-refresh-buffer-hook #'magit-review--refresh-buffer)
        (when magit-review-poll-interval
          (setq magit-review--timer
                (run-with-timer magit-review-poll-interval magit-review-poll-interval
                                #'magit-review--poll))))
    (remove-hook 'magit-refresh-buffer-hook #'magit-review--refresh-buffer))
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (cond
       ((derived-mode-p 'magit-mode)
        (if magit-review-mode
            (magit-review--refresh-buffer)
          (when magit-review-buffer-mode (magit-review-buffer-mode -1))
          (remove-overlays (point-min) (point-max) 'magit-review t)
          (setq magit-review--root nil magit-review--target nil)))
       ((and magit-review-mode magit-review-view--id)
        (with-demoted-errors "magit-review: %S" (magit-review--view-render)))))))

;;;; Thread lookup

(defun magit-review--assert-target ()
  "Signal an error unless the current buffer shows a review target."
  (unless (and magit-review-buffer-mode magit-review--target)
    (user-error "No reviewable commit or range here (use a revision or A..B diff buffer)")))

(defun magit-review--review ()
  "Return the review of the current buffer's target."
  (magit-review-read magit-review--root (magit-review-target-key magit-review--target)))

(defun magit-review--buffer-threads ()
  "Return all threads of the current buffer's target."
  (plist-get (magit-review--review) :threads))

(defun magit-review--ids-at-point ()
  "Return the thread ids whose anchor covers point, most specific first."
  (let* ((pos (point))
         (hits (cl-remove-if-not (lambda (p) (<= (plist-get p :beg) pos (plist-get p :end)))
                                 magit-review--placements)))
    (delete-dups
     (cl-loop for p in (sort hits (lambda (a b) (< (- (plist-get a :end) (plist-get a :beg))
                                                   (- (plist-get b :end) (plist-get b :beg)))))
              append (plist-get p :ids)))))

(defun magit-review--thread-candidate (thread)
  "Return a completion candidate string for THREAD."
  (let ((c (car (plist-get thread :comments))))
    (format "%s %s %s — %s: %s" (plist-get thread :id)
            (if (magit-review-open-p thread) "[open]" "[resolved]")
            (magit-review-anchor-label (plist-get thread :anchor))
            (plist-get c :author)
            (magit-review--first-line (plist-get c :body) 50))))

(defun magit-review--read-thread (prompt)
  "Return the thread at point, or read one with PROMPT.
In a thread buffer, return its thread, freshly read from disk."
  (if magit-review-view--id
      (or (nth 2 (condition-case nil
                     (magit-review-find-thread magit-review--root magit-review-view--id)
                   (magit-review-error nil)))
          (user-error "Thread %s no longer exists" magit-review-view--id))
    (magit-review--read-thread-1 prompt)))

(defun magit-review--read-thread-1 (prompt)
  "Return the thread at point in a Magit buffer, or read one with PROMPT."
  (magit-review--assert-target)
  (let* ((threads (magit-review--buffer-threads))
         (ids (magit-review--ids-at-point))
         (here (delq nil (mapcar (lambda (id)
                                   (cl-find id threads :key (lambda (th) (plist-get th :id))
                                            :test #'equal))
                                 ids)))
         (choices (or here threads)))
    (cond
     ((null choices) (user-error "No review threads here"))
     ((null (cdr choices)) (car choices))
     (t (let* ((cands (mapcar (lambda (th) (cons (magit-review--thread-candidate th) th)) choices))
               (pick (completing-read prompt cands nil t nil nil (caar cands))))
          (cdr (assoc pick cands)))))))

(defun magit-review--read-comment (thread prompt &optional latest)
  "Read a comment of THREAD with PROMPT, defaulting to your latest one.
If LATEST, default to the latest comment by anyone instead.  In a
thread buffer, the comment at point is used without asking."
  (let* ((comments (plist-get thread :comments))
         (at-point (and magit-review-view--id
                        (get-text-property (point) 'magit-review-comment)))
         (here (and at-point (cl-find at-point comments
                                      :key (lambda (c) (plist-get c :id)) :test #'equal))))
    (cond
     (here here)
     ((null (cdr comments))
      (car comments))
     (latest
      (let* ((cands (mapcar (lambda (c)
                              (cons (format "%s %s: %s" (plist-get c :id) (plist-get c :author)
                                            (magit-review--first-line (plist-get c :body) 60))
                                    c))
                            comments))
             (pick (completing-read prompt cands nil t nil nil (car (car (last cands))))))
        (cdr (assoc pick cands))))
     (t
      (let* ((cands (mapcar (lambda (c)
                              (cons (format "%s %s: %s" (plist-get c :id) (plist-get c :author)
                                            (magit-review--first-line (plist-get c :body) 60))
                                    c))
                            comments))
             (mine (cl-find-if (lambda (e) (equal (plist-get (cdr e) :author) (magit-review--me)))
                               (reverse cands)))
             (pick (completing-read prompt cands nil t nil nil (car (or mine (car cands))))))
        (cdr (assoc pick cands)))))))

;;;; Composing

(defvar-local magit-review--edit-callback nil)
(defvar-local magit-review--edit-winconf nil)
(defvar-local magit-review--edit-root nil)

(defvar magit-review-edit-mode-map (make-sparse-keymap)
  "Keymap for `magit-review-edit-mode'.")

(define-minor-mode magit-review-edit-mode
  "Minor mode for composing review comments.
\\<magit-review-edit-mode-map>Finish with \\[magit-review-edit-finish], \
cancel with \\[magit-review-edit-cancel]."
  :lighter " Review"
  :keymap magit-review-edit-mode-map)

(defun magit-review--edit-major-mode ()
  "Return the major mode function for comment buffers."
  (or magit-review-edit-major-mode
      (if (fboundp 'markdown-mode) 'markdown-mode 'text-mode)))

(defun magit-review--compose (title initial callback)
  "Pop up a buffer to compose a comment.
TITLE describes the context, INITIAL is the initial text and CALLBACK
is called with the body; its errors keep the buffer open."
  (let ((root magit-review--root)
        (winconf (current-window-configuration))
        (buf (generate-new-buffer (format "*magit-review: %s*" title))))
    (with-current-buffer buf
      (funcall (magit-review--edit-major-mode))
      (magit-review-edit-mode 1)
      (setq magit-review--edit-callback callback
            magit-review--edit-winconf winconf
            magit-review--edit-root root)
      (setq header-line-format
            (substitute-command-keys
             (format "%s  —  \\<magit-review-edit-mode-map>\\[magit-review-edit-finish] submit, \\[magit-review-edit-cancel] cancel"
                     title)))
      (when initial (insert initial))
      (goto-char (point-max))
      (set-buffer-modified-p nil))
    (pop-to-buffer buf '((display-buffer-below-selected) (window-height . 10)))
    buf))

(defun magit-review-edit-finish ()
  "Submit the comment being edited."
  (interactive)
  (let ((body (string-trim (buffer-string)))
        (callback magit-review--edit-callback)
        (winconf magit-review--edit-winconf)
        (root magit-review--edit-root)
        (buf (current-buffer)))
    (when (string-empty-p body)
      (user-error "Empty comment; use %s to cancel"
                  (substitute-command-keys "\\[magit-review-edit-cancel]")))
    (funcall callback body)
    (set-buffer-modified-p nil)
    (kill-buffer buf)
    (when (window-configuration-p winconf)
      (set-window-configuration winconf))
    (when root (magit-review--refresh-repo root))))

(defun magit-review-edit-cancel ()
  "Abort editing the comment."
  (interactive)
  (let ((winconf magit-review--edit-winconf))
    (when (or (not (buffer-modified-p))
              (string-empty-p (string-trim (buffer-string)))
              (yes-or-no-p "Discard this comment? "))
      (set-buffer-modified-p nil)
      (kill-buffer (current-buffer))
      (when (window-configuration-p winconf)
        (set-window-configuration winconf)))))

;;;; Commands

(defun magit-review--region-entries (scan beg end)
  "Return (FILE . ENTRIES) for diff lines between BEG and END in SCAN."
  (let* ((bbeg (save-excursion (goto-char beg) (pos-bol)))
         (bend (save-excursion (goto-char end)
                               (if (and (bolp) (> end beg)) (1- (pos-bol)) (pos-bol))))
         result)
    (dolist (f (plist-get scan :files))
      (let ((lines (cl-remove-if-not (lambda (e) (<= bbeg (car e) bend)) (plist-get f :lines))))
        (when lines (push (cons f lines) result))))
    (when (cdr result) (user-error "Region spans several files"))
    (car result)))

(defun magit-review--anchor-at-point ()
  "Return (ANCHOR SNIPPET LABEL) for the line, region, file or commit at point."
  (let* ((scan (magit-review--scan))
         (section (magit-current-section))
         (region (use-region-p))
         (sel (cond (region (magit-review--region-entries scan (region-beginning) (region-end)))
                    ((and section (eq (oref section type) 'hunk))
                     (if (< (point) (oref section content))
                         ;; On the hunk heading: the whole hunk.
                         (magit-review--region-entries scan (oref section content)
                                                       (oref section end))
                       (magit-review--region-entries scan (point) (point)))))))
    (cond
     ((and sel magit-review--merge)
      (user-error "Line comments are not supported on merge commits"))
     (sel
      (let* ((file (car sel))
             (lines (mapcar #'magit-review--line-plist (cdr sel)))
             (anchor (magit-review-anchor-from-lines (plist-get file :path)
                                                     (plist-get file :old-path) lines)))
        (list anchor (magit-review-snippet lines) (magit-review-anchor-label anchor))))
     (region (user-error "Region does not contain diff lines"))
     ((and section (magit-section-match '(file hunk) section))
      (let ((fs (if (eq (oref section type) 'file) section (oref section parent))))
        (list (list :kind "file" :path (oref fs value)
                    :old_path (or (oref fs source) (oref fs value)))
              nil (oref fs value))))
     (t (list (list :kind "commit") nil "commit")))))

(defun magit-review--target-label ()
  "Return a short label of the current target."
  (let ((key (magit-review-target-key magit-review--target)))
    (mapconcat (lambda (s) (substring s 0 (min 8 (length s)))) (split-string key "\\.\\.") "..")))

(defun magit-review--new-thread (anchor snippet label)
  "Compose a new thread on ANCHOR with SNIPPET described by LABEL."
  (let ((root magit-review--root)
        (target magit-review--target)
        (author (magit-review--me)))
    (deactivate-mark)
    (magit-review--compose
     (format "comment on %s @ %s" label (magit-review--target-label))
     nil
     (lambda (body)
       (magit-review-add-thread root target anchor body author snippet)))))

;;;###autoload
(defun magit-review-comment ()
  "Comment on the region, line, hunk, file or commit at point.
With an active region the comment covers all selected diff lines,
including removed ones.  On a hunk heading it covers the hunk, on a
file heading the file, elsewhere the whole commit or range."
  (interactive)
  (magit-review--assert-target)
  (apply #'magit-review--new-thread (magit-review--anchor-at-point)))

(defun magit-review-comment-file ()
  "Comment on the file at point."
  (interactive)
  (magit-review--assert-target)
  (let ((fs (magit-section-case
              (file (magit-current-section))
              (hunk (oref (magit-current-section) parent))
              (t (user-error "Not on a file")))))
    (magit-review--new-thread (list :kind "file" :path (oref fs value)
                                    :old_path (or (oref fs source) (oref fs value)))
                              nil (oref fs value))))

(defun magit-review-comment-commit ()
  "Comment on the commit or range as a whole."
  (interactive)
  (magit-review--assert-target)
  (magit-review--new-thread (list :kind "commit") nil
                            (if (equal (plist-get magit-review--target :type) "range")
                                "range" "commit")))

(defun magit-review-reply ()
  "Reply to the thread at point."
  (interactive)
  (let* ((thread (magit-review--read-thread "Reply to thread: "))
         (root magit-review--root)
         (author (magit-review--me))
         (id (plist-get thread :id)))
    (magit-review--compose
     (format "reply to %s on %s" id (magit-review-anchor-label (plist-get thread :anchor)))
     nil
     (lambda (body) (magit-review-add-reply root id body author)))))

(defun magit-review-toggle-resolved ()
  "Resolve the thread at point, or reopen it if resolved."
  (interactive)
  (let* ((thread (magit-review--read-thread "Resolve/reopen thread: "))
         (status (if (magit-review-open-p thread) "resolved" "open")))
    (magit-review-set-status magit-review--root (plist-get thread :id) status (magit-review--me))
    (setf (alist-get (plist-get thread :id) magit-review--expanded nil 'remove #'equal) nil)
    (magit-review--refresh-repo magit-review--root)
    (message "Thread %s %s" (plist-get thread :id) (if (equal status "open") "reopened" status))))

(defun magit-review-edit ()
  "Edit a comment of the thread at point."
  (interactive)
  (let* ((thread (magit-review--read-thread "Edit comment in thread: "))
         (comment (magit-review--read-comment thread "Edit comment: "))
         (root magit-review--root)
         (id (plist-get comment :id)))
    (magit-review--compose (format "edit comment %s" id) (plist-get comment :body)
                           (lambda (body) (magit-review-edit-comment root id body)))))

(defun magit-review-delete ()
  "Delete the thread at point or one of its comments."
  (interactive)
  (let* ((thread (magit-review--read-thread "Delete in thread: "))
         (comments (plist-get thread :comments))
         (id (if (null (cdr comments))
                 (plist-get thread :id)
               (let* ((cands (cons (cons "Whole thread" (plist-get thread :id))
                                   (mapcar (lambda (c)
                                             (cons (format "Comment %s %s: %s" (plist-get c :id)
                                                           (plist-get c :author)
                                                           (magit-review--first-line (plist-get c :body) 50))
                                                   (plist-get c :id)))
                                           comments)))
                      (pick (completing-read "Delete: " cands nil t nil nil "Whole thread")))
                 (cdr (assoc pick cands))))))
    (when (yes-or-no-p (format "Delete %s %s? "
                               (if (equal id (plist-get thread :id)) "thread" "comment") id))
      (magit-review-delete-id magit-review--root id)
      (magit-review--refresh-repo magit-review--root))))

(defun magit-review-toggle-thread ()
  "Expand or collapse the thread at point."
  (interactive)
  (let* ((thread (magit-review--read-thread "Toggle thread: "))
         (id (plist-get thread :id)))
    (setf (alist-get id magit-review--expanded nil nil #'equal)
          (not (magit-review--expanded-p thread)))
    (magit-review--render)))

(defun magit-review-toggle-display ()
  "Show or hide inline threads in the current buffer."
  (interactive)
  (magit-review--assert-target)
  (setq magit-review--hidden (not magit-review--hidden))
  (magit-review--render)
  (message "Review threads %s" (if magit-review--hidden "hidden" "shown")))

(defun magit-review--in-scope-p (thread me &optional scope)
  "Return non-nil if THREAD is visited in navigation SCOPE for author ME.
SCOPE defaults to `magit-review-navigation-scope'."
  (pcase (or scope magit-review-navigation-scope)
    ('open (magit-review-open-p thread))
    ('needs-reply (and (magit-review-open-p thread) (magit-review-awaiting-reply-p thread me)))
    (_ t)))

(defun magit-review--scope-label (&optional scope)
  "Return a short label for navigation SCOPE."
  (pcase (or scope magit-review-navigation-scope)
    ('open "open")
    ('needs-reply "needs my reply")
    (_ "all")))

(defun magit-review--thread-positions ()
  "Return the buffer positions of rendered threads in the navigation scope."
  (let ((me (magit-review--me)))
    (sort (delete-dups
           (cl-loop for p in magit-review--placements
                    when (cl-some (lambda (id)
                                    (when-let* ((th (cl-find id magit-review--threads
                                                             :key (lambda (x) (plist-get x :id))
                                                             :test #'equal)))
                                      (magit-review--in-scope-p th me)))
                                  (plist-get p :ids))
                    collect (if (eq (plist-get p :type) 'commit)
                                (plist-get p :pos)
                              (plist-get p :beg))))
          #'<)))

(defvar magit-review--pending-jump nil
  "(BUFFER DIRECTION COMMIT) previewed at a commit boundary by `{' or `}'.")

(defun magit-review--log-order (root)
  "Return commits reachable from HEAD and branches in ROOT, newest first.
This is the order of Magit's log and status buffers."
  (magit-review--git-lines root "rev-list" "--topo-order" "HEAD" "--branches"))

(defun magit-review--adjacent-commit (direction)
  "Return (COMMIT . REVIEW) of the next reviewed commit in DIRECTION.
DIRECTION is `next' (older, down the log) or `previous' (newer).  Only
commits with threads in the navigation scope count."
  (let* ((root magit-review--root)
         (current (plist-get magit-review--target :tip))
         (me (magit-review--me))
         (candidates (make-hash-table :test #'equal)))
    (dolist (key (magit-review-list-keys root))
      (unless (or (string-search ".." key) (equal key current))
        (let ((review (ignore-errors (magit-review-read root key))))
          (when (cl-some (lambda (th) (magit-review--in-scope-p th me))
                         (plist-get review :threads))
            (puthash key review candidates)))))
    (when (> (hash-table-count candidates) 0)
      (let* ((order (magit-review--log-order root))
             (older (cdr (member current order))))
        (unless (member current order)
          (user-error "%s is not on HEAD or a branch, so there is no next/previous commit"
                      (substring current 0 7)))
        (cl-loop for sha in (if (eq direction 'next)
                                older
                              (cdr (member current (reverse order))))
                 when (gethash sha candidates)
                 return (cons sha (gethash sha candidates)))))))

(defun magit-review--jump-to-commit (commit direction)
  "Show COMMIT and move to its first or last thread.
DIRECTION is `next' for the first thread, `previous' for the last."
  (setq magit-review--pending-jump nil)
  (magit-show-commit commit)
  (when-let* ((buf (cl-find-if
                    (lambda (b)
                      (with-current-buffer b
                        (and (derived-mode-p 'magit-revision-mode)
                             magit-review--target
                             (equal (plist-get magit-review--target :tip) commit))))
                    (mapcar #'window-buffer (window-list)))))
    (select-window (get-buffer-window buf))
    (when-let* ((positions (magit-review--thread-positions)))
      (goto-char (if (eq direction 'next) (car positions) (car (last positions))))
      (magit-section-update-highlight))
    (message "%s %s" (substring commit 0 7)
             (or (plist-get magit-review--target :subject) ""))))

(defun magit-review--navigate (direction command)
  "Move to the next thread in DIRECTION, crossing commits at the boundary.
COMMAND is the invoking command, used to detect a repeated key."
  (magit-review--assert-target)
  (let* ((positions (magit-review--thread-positions))
         (pos (if (eq direction 'next)
                  (cl-find-if (lambda (p) (> p (pos-eol))) positions)
                (cl-find-if (lambda (p) (< p (pos-bol))) (reverse positions))))
         (keys (and (eq this-command command) (key-description (this-command-keys))))
         (key (if (and keys (not (string-empty-p keys)) (not (string-search " " keys)))
                  keys
                (if (eq direction 'next) "}" "{")))
         (word (if (eq direction 'next) "next" "previous")))
    (cond
     (pos
      (setq magit-review--pending-jump nil)
      (goto-char pos)
      (magit-section-update-highlight))
     ((not (and (derived-mode-p 'magit-revision-mode)
                (equal (plist-get magit-review--target :type) "commit")))
      (user-error "No %s review thread in this range (scope: %s)"
                  word (magit-review--scope-label)))
     ((and (eq last-command command)
           (equal (butlast magit-review--pending-jump) (list (current-buffer) direction)))
      (magit-review--jump-to-commit (nth 2 magit-review--pending-jump) direction))
     (t
      (pcase-let ((`(,commit . ,review) (magit-review--adjacent-commit direction)))
        (unless commit
          (setq magit-review--pending-jump nil)
          (user-error "No %s review thread or reviewed commit (scope: %s)"
                      word (magit-review--scope-label)))
        (setq magit-review--pending-jump (list (current-buffer) direction commit))
        (message "No %s thread here.  %s commit: %s %s  %s — press %s again to open it"
                 word (capitalize word) (substring commit 0 7)
                 (magit-review--badge (magit-review--thread-counts
                                       (plist-get review :threads) (magit-review--me)))
                 (magit-review--first-line (plist-get (plist-get review :target) :subject) 50)
                 key))))))

(defun magit-review-next-thread ()
  "Move to the next thread in `magit-review-navigation-scope'.
After the last thread of a commit, preview the next (older) reviewed
commit; pressing the key again opens it at its first thread.  Range
diff buffers stay within the range."
  (interactive)
  (magit-review--navigate 'next 'magit-review-next-thread))

(defun magit-review-previous-thread ()
  "Move to the previous thread in `magit-review-navigation-scope'.
Before the first thread of a commit, preview the previous (newer)
reviewed commit; pressing the key again opens it at its last thread.
Range diff buffers stay within the range."
  (interactive)
  (magit-review--navigate 'previous 'magit-review-previous-thread))

(defun magit-review-cycle-navigation-scope ()
  "Cycle `magit-review-navigation-scope' between all, open and needs-reply."
  (interactive)
  (setq magit-review-navigation-scope
        (pcase magit-review-navigation-scope
          ('all 'open)
          ('open 'needs-reply)
          (_ 'all)))
  (setq magit-review--pending-jump nil)
  (message "Thread navigation scope: %s" (magit-review--scope-label)))

(defun magit-review--scope-description ()
  "Describe the navigation scope for the review menu."
  (format "Scope: %s" (propertize (magit-review--scope-label) 'face 'transient-value)))

(defun magit-review--goto-thread (id)
  "Move point to the rendered thread ID in the current buffer."
  (when-let* ((p (cl-find-if (lambda (p) (member id (plist-get p :ids))) magit-review--placements)))
    (goto-char (if (eq (plist-get p :type) 'commit) (plist-get p :pos) (plist-get p :beg)))))

;;;###autoload
(defun magit-review-reanchor (&optional explicit)
  "Carry threads of amended or rebased commits forward.
Detect rewritten commits automatically.  With prefix argument
EXPLICIT, read the old and new commit."
  (interactive "P")
  (let* ((root (or (magit-toplevel) (user-error "Not in a git repository")))
         (pairs (if explicit
                    (list (cons (read-string "Old commit (full id): ")
                                (magit-review--rev-parse-or-error
                                 root (magit-read-branch-or-commit "New commit"))))
                  (magit-review-detect-rewrites root)))
         (results (and pairs (magit-review-apply-rewrites root pairs))))
    (magit-review--refresh-repo root)
    (if results
        (message "Re-anchored %s"
                 (mapconcat (lambda (r) (format "%s→%s (%d threads, %d outdated)"
                                                (substring (nth 0 r) 0 7) (substring (nth 1 r) 0 7)
                                                (nth 2 r) (nth 3 r)))
                            results ", "))
      (message "No rewritten reviewed commits found"))))

(defun magit-review--emacs-program ()
  "Return the Emacs executable for the hook."
  (or (executable-find "emacs")
      (expand-file-name invocation-name invocation-directory)))

;;;###autoload
(defun magit-review-install-cli ()
  "Install the magit-review command line tool as `magit-review-cli-program'.
It is a small launcher that runs this package's CLI in `emacs --batch',
for agents and git hooks.  It keeps working after package upgrades."
  (interactive)
  (let ((file (expand-file-name magit-review-cli-program))
        (lib (or (locate-library "magit-review-cli")
                 (user-error "Cannot find magit-review-cli on `load-path'"))))
    (when (and (or (file-exists-p file) (file-symlink-p file))
               (not (magit-review-launcher-p file))
               (not (yes-or-no-p (format "Replace %s with a magit-review launcher? " file))))
      (user-error "Aborted"))
    (magit-review-launcher-install file (file-name-directory lib)
                                   (magit-review--emacs-program))
    (let ((found (executable-find "magit-review")))
      (message "Installed %s%s" file
               (cond ((and found (file-equal-p found file)) "")
                     (found (format "; note that `magit-review' on `exec-path' is %s" found))
                     (t (format "; add %s to PATH so agents find it"
                                (file-name-directory file))))))))

;;;###autoload
(defun magit-review-install-hook (&optional force)
  "Install a git post-rewrite hook carrying threads through amend/rebase.
The hook runs `magit-review-cli-program'.  With prefix argument FORCE,
append to an existing foreign hook."
  (interactive "P")
  (let ((root (or (magit-toplevel) (user-error "Not in a git repository")))
        (cli (expand-file-name magit-review-cli-program)))
    (unless (file-executable-p cli)
      (user-error "No CLI at %s; run `magit-review-install-cli' first" cli))
    (magit-review--export-store-default)
    (let ((file (magit-review-hook-install root cli (magit-review--emacs-program) force))
          (recorded (magit-review-hook-store-setting root)))
      (message "Installed %s%s" file
               (if recorded
                   (format " (with --store-dir %s from %s; reinstall if that changes)"
                           recorded (plist-get (magit-review-store-location root) :source))
                 "")))))

;;;###autoload
(defun magit-review-store-info ()
  "Show where this repository's review store lives and why."
  (interactive)
  (let* ((root (or (magit-toplevel) (user-error "Not in a git repository")))
         (_ (magit-review-clear-store-cache root))
         (loc (magit-review-store-location root)))
    (message "Review store: %s  (from %s%s)%s"
             (abbreviate-file-name (plist-get loc :dir))
             (plist-get loc :source)
             (if (plist-get loc :external) ", outside the worktree" ", inside the worktree")
             (if (file-directory-p (plist-get loc :dir)) "" "; not created yet"))))

(defun magit-review-uninstall-hook ()
  "Remove the magit-review post-rewrite hook."
  (interactive)
  (let ((root (or (magit-toplevel) (user-error "Not in a git repository"))))
    (message (if (magit-review-hook-uninstall root)
                 "Removed magit-review post-rewrite hook"
               "No magit-review hook installed"))))

;;;; Thread buffer

(defvar-local magit-review-view--winconf nil
  "Window configuration to restore when quitting a thread buffer.")

(defvar magit-review-view-mode-map (make-sparse-keymap)
  "Keymap for `magit-review-view-mode'.")

(define-minor-mode magit-review-view-mode
  "Minor mode for buffers showing one review thread as plain text.
\\{magit-review-view-mode-map}"
  :lighter " Thread"
  :keymap magit-review-view-mode-map)

(defun magit-review--view-major-mode ()
  "Return the major mode for thread buffers."
  (if (fboundp 'markdown-view-mode) 'markdown-view-mode 'text-mode))

(defun magit-review--view-insert-linkified (text)
  "Insert TEXT with clickable URLs and paths."
  (insert (magit-review--linkify text magit-review--root)))

(defun magit-review--view-insert (key review thread)
  "Insert THREAD of REVIEW (stored under KEY) as Markdown text."
  (let* ((target (plist-get review :target))
         (anchor (plist-get thread :anchor))
         (open (magit-review-open-p thread)))
    (insert (format "# Thread %s · %s%s\n\n" (plist-get thread :id)
                    (if open "open" "resolved")
                    (if (plist-get thread :outdated) " · outdated" "")))
    (insert (format "- %s: `%s` %s\n"
                    (if (equal (plist-get target :type) "range") "Range" "Commit")
                    (mapconcat (lambda (s) (substring s 0 (min 8 (length s))))
                               (split-string key "\\.\\.") "..")
                    (or (plist-get target :subject) "")))
    (insert "- Anchor: ")
    (magit-review--view-insert-linkified (magit-review-anchor-label anchor))
    (insert "\n")
    (unless open
      (insert (format "- Resolved by %s %s\n" (or (plist-get thread :resolved_by) "?")
                      (magit-review-format-age (plist-get thread :resolved_at)))))
    (when-let* ((snippet (plist-get thread :snippet)))
      (insert (if (plist-get thread :outdated) "\nOriginally commented code:\n" "\n")
              "\n```diff\n" (string-join snippet "\n") "\n```\n"))
    (dolist (c (plist-get thread :comments))
      (let ((beg (point)))
        (insert (format "\n## %s · %s%s\n\n" (or (plist-get c :author) "?")
                        (magit-review-format-age (plist-get c :created_at))
                        (if (plist-get c :edited_at) " (edited)" "")))
        (magit-review--view-insert-linkified (or (plist-get c :body) ""))
        (insert "\n")
        (put-text-property beg (point) 'magit-review-comment (plist-get c :id))))))

(defun magit-review--view-render ()
  "Redraw the current thread buffer from disk, keeping point."
  (let* ((entry (condition-case nil
                    (magit-review-find-thread magit-review--root magit-review-view--id)
                  (magit-review-error nil)))
         (comment (get-text-property (point) 'magit-review-comment))
         (offset (and comment
                      (- (point) (or (previous-single-property-change
                                      (1+ (point)) 'magit-review-comment)
                                     (point-min)))))
         (line (line-number-at-pos))
         (col (current-column))
         (inhibit-read-only t))
    (setq magit-review--rendered-stamp (magit-review--store-stamp magit-review--root))
    (erase-buffer)
    (if entry
        (apply #'magit-review--view-insert entry)
      (insert (format "Thread %s no longer exists.\n" magit-review-view--id)))
    (let ((start (and comment (text-property-any (point-min) (point-max)
                                                 'magit-review-comment comment))))
      (if start
          (goto-char (min (+ start offset) (point-max)))
        (goto-char (point-min))
        (forward-line (1- line))
        (move-to-column col)))
    (set-buffer-modified-p nil)))

;;;###autoload
(defun magit-review-view-thread (&optional id)
  "Show the thread at point (or thread ID) in a read-only buffer.
There the thread is real text that can be searched, selected and
copied, with clickable links.

\\{magit-review-view-mode-map}"
  (interactive)
  (let* ((root (or magit-review--root (user-error "No review here")))
         (id (or id (plist-get (magit-review--read-thread "View thread: ") :id)))
         (winconf (current-window-configuration))
         (buf (get-buffer-create (format "*magit-review: thread %s*" id))))
    (with-current-buffer buf
      (unless magit-review-view-mode
        (let ((inhibit-read-only t))
          (funcall (magit-review--view-major-mode)))
        (magit-review-view-mode 1)
        (setq buffer-read-only t)
        (setq magit-review-view--winconf winconf))
      (setq magit-review--root root
            magit-review-view--id id
            default-directory root)
      (magit-review--view-render)
      (goto-char (point-min)))
    (pop-to-buffer buf '((display-buffer-reuse-window display-buffer-below-selected)
                         (window-height . 0.45)))
    buf))

(defun magit-review-view-thread-at-mouse (event)
  "Open the thread whose header was clicked with EVENT."
  (interactive "e")
  (let ((id (magit-review--event-property event 'magit-review-thread-id))
        (win (posn-window (event-start event))))
    (unless id (user-error "No thread here"))
    (with-selected-window (if (windowp win) win (selected-window))
      (magit-review-view-thread id))
    (select-window (get-buffer-window (format "*magit-review: thread %s*" id)))))

(defun magit-review-view-quit ()
  "Close the thread buffer and restore the previous windows."
  (interactive)
  (let ((winconf magit-review-view--winconf)
        (buf (current-buffer)))
    (if (and (window-configuration-p winconf)
             (frame-live-p (window-configuration-frame winconf)))
        (set-window-configuration winconf)
      (quit-window))
    (kill-buffer buf)))

(defun magit-review-view-refresh ()
  "Reload the thread buffer from disk."
  (interactive)
  (magit-review--view-render))

(defun magit-review--view-comment-starts ()
  "Return the positions where comments start in a thread buffer."
  (let ((p (point-min)) starts)
    (while (setq p (text-property-not-all p (point-max) 'magit-review-comment nil))
      (push (save-excursion (goto-char p) (skip-chars-forward "\n") (point)) starts)
      (setq p (or (next-single-property-change p 'magit-review-comment) (point-max))))
    (nreverse starts)))

(defun magit-review-view-next-comment ()
  "Move to the next comment in a thread buffer."
  (interactive)
  (if-let* ((pos (cl-find-if (lambda (p) (> p (point))) (magit-review--view-comment-starts))))
      (goto-char pos)
    (user-error "No next comment")))

(defun magit-review-view-previous-comment ()
  "Move to the previous comment in a thread buffer."
  (interactive)
  (if-let* ((pos (cl-find-if (lambda (p) (< p (point)))
                             (reverse (magit-review--view-comment-starts)))))
      (goto-char pos)
    (user-error "No previous comment")))

;;;; Copying and links

(defun magit-review-copy-comment ()
  "Copy a comment of the thread at point to the kill ring.
With several comments, ask which, defaulting to the latest.  In a
thread buffer, copy the comment at point."
  (interactive)
  (let* ((thread (magit-review--read-thread "Copy from thread: "))
         (comment (magit-review--read-comment thread "Copy comment: " t))
         (body (plist-get comment :body)))
    (kill-new body)
    (message "Copied comment by %s (%d characters)" (plist-get comment :author) (length body))))

(defun magit-review--thread-links (thread)
  "Return the distinct link targets in THREAD's comments, in order."
  (let (targets)
    (dolist (c (plist-get thread :comments))
      (pcase-dolist (`(,_ ,_ ,target) (magit-review--find-links (or (plist-get c :body) "")
                                                                magit-review--root))
        (cl-pushnew target targets :test #'equal)))
    (nreverse targets)))

(defun magit-review-open-link ()
  "Open a URL or local file path mentioned in the thread at point.
Open it directly if there is only one, otherwise choose with
completion.  In a thread buffer, a link at point is opened directly."
  (interactive)
  (if-let* ((here (get-text-property (point) 'magit-review-link)))
      (magit-review--open-target here)
    (let* ((thread (magit-review--read-thread "Open link from thread: "))
           (targets (magit-review--thread-links thread)))
      (pcase targets
        ('nil (user-error "No links or existing file paths in thread %s" (plist-get thread :id)))
        (`(,one) (magit-review--open-target one))
        (_ (let* ((cands (mapcar (lambda (tg) (cons (magit-review--link-label tg) tg)) targets))
                  (pick (completing-read "Open: " cands nil t nil nil (caar cands))))
             (magit-review--open-target (cdr (assoc pick cands)))))))))

;;;; Thread list

(defvar-local magit-review-list--root nil)
(defvar-local magit-review-list--all nil)
(defvar-local magit-review-list--awaiting nil)

(defvar magit-review-list-mode-map (make-sparse-keymap)
  "Keymap for `magit-review-list-mode'.")

(define-derived-mode magit-review-list-mode tabulated-list-mode "Review Threads"
  "List review threads of a repository."
  (setq tabulated-list-format [("Commit" 17 t) ("Status" 16 t) ("Location" 30 t)
                               ("Last" 12 t) ("Comment" 0 nil)])
  (setq tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'magit-review-list--refresh nil t)
  (tabulated-list-init-header))

(defun magit-review-list--refresh ()
  "Recompute the thread list."
  (setq tabulated-list-entries
        (cl-loop for (key _review th) in (magit-review-all-threads magit-review-list--root)
                 when (and (or magit-review-list--all (magit-review-open-p th))
                           (or (not magit-review-list--awaiting)
                               (magit-review-awaiting-reply-p th (magit-review--me))))
                 collect
                 (let* ((cs (plist-get th :comments))
                        (last (car (last cs))))
                   (list (list key (plist-get th :id))
                         (vector (mapconcat (lambda (s) (substring s 0 (min 8 (length s))))
                                            (split-string key "\\.\\.") "..")
                                 (concat (if (magit-review-open-p th)
                                             (propertize "open" 'face 'magit-review-open)
                                           (propertize "resolved" 'face 'magit-review-resolved))
                                         (if (plist-get th :outdated)
                                             (propertize " outdated" 'face 'magit-review-outdated)
                                           ""))
                                 (magit-review-anchor-label (plist-get th :anchor))
                                 (magit-review-format-age (plist-get last :created_at))
                                 (format "%s: %s%s" (plist-get last :author)
                                         (magit-review--first-line (plist-get last :body) 70)
                                         (if (cdr cs) (format " (%d)" (length cs)) ""))))))))

;;;###autoload
(defun magit-review-list ()
  "List open review threads of the current repository."
  (interactive)
  (let ((root (or (magit-toplevel) (user-error "Not in a git repository"))))
    (with-current-buffer (get-buffer-create
                          (format "*magit-review: %s*"
                                  (file-name-nondirectory (directory-file-name root))))
      (magit-review-list-mode)
      (setq magit-review-list--root root
            magit-review--root root
            default-directory root)
      (magit-review-list--refresh)
      (tabulated-list-print)
      (pop-to-buffer (current-buffer)))))

(defun magit-review-list-toggle-awaiting ()
  "Toggle showing only threads whose latest comment is not yours."
  (interactive)
  (setq magit-review-list--awaiting (not magit-review-list--awaiting))
  (setq mode-name (if magit-review-list--awaiting "Review Threads[awaiting me]" "Review Threads"))
  (revert-buffer)
  (message (if magit-review-list--awaiting "Showing threads awaiting your reply"
             "Showing all open threads")))

(defun magit-review-list-toggle-all ()
  "Toggle showing resolved threads."
  (interactive)
  (setq magit-review-list--all (not magit-review-list--all))
  (revert-buffer))

(defun magit-review-list-toggle-resolved ()
  "Resolve or reopen the thread at point."
  (interactive)
  (pcase-let* ((`(,_key ,id) (or (tabulated-list-get-id) (user-error "No thread here")))
               (thread (nth 2 (magit-review-find-thread magit-review-list--root id))))
    (magit-review-set-status magit-review-list--root id
                             (if (magit-review-open-p thread) "resolved" "open")
                             (magit-review--me))
    (magit-review--refresh-repo magit-review-list--root)
    (revert-buffer)))

(defun magit-review-list-visit ()
  "Show the thread at point in its revision or diff buffer."
  (interactive)
  (pcase-let ((`(,key ,id) (or (tabulated-list-get-id) (user-error "No thread here")))
              (default-directory magit-review-list--root))
    (if (string-search ".." key)
        (magit-diff-range key)
      (magit-show-commit key))
    (when-let* ((win (cl-find-if
                      (lambda (w)
                        (with-current-buffer (window-buffer w)
                          (and magit-review--target
                               (equal (magit-review-target-key magit-review--target) key))))
                      (window-list))))
      (select-window win)
      (magit-review--goto-thread id))))

;;;; Menu

;;;###autoload (autoload 'magit-review-dispatch "magit-review" nil t)
(transient-define-prefix magit-review-dispatch ()
  "Review threads on the current commit or range."
  [["Comment"
    (";" "Line, region or hunk" magit-review-comment)
    ("f" "File" magit-review-comment-file)
    ("c" "Commit / range" magit-review-comment-commit)
    ("r" "Reply" magit-review-reply)]
   ["Thread"
    ("x" "Resolve / reopen" magit-review-toggle-resolved)
    ("e" "Edit comment" magit-review-edit)
    ("k" "Delete" magit-review-delete)
    ("TAB" "Expand / collapse" magit-review-toggle-thread)
    ("v" "View in buffer" magit-review-view-thread)
    ("w" "Copy comment" magit-review-copy-comment)
    ("o" "Open link" magit-review-open-link)]
   ["Navigate"
    ("n" "Next thread" magit-review-next-thread :transient t)
    ("p" "Previous thread" magit-review-previous-thread :transient t)
    ("s" magit-review-cycle-navigation-scope :description magit-review--scope-description
     :transient t)
    ("t" "Show / hide all" magit-review-toggle-display)
    ("l" "List threads" magit-review-list)]
   ["Rewrites"
    ("R" "Re-anchor rewritten" magit-review-reanchor)
    ("H" "Install git hook" magit-review-install-hook)
    ("i" "Store location" magit-review-store-info)]])

;;;; Keys and reloading

;; Keymaps are filled here, at top level, rather than in their
;; definitions: `defvar' does not re-evaluate, so this way reloading the
;; file (see `magit-review-reload') updates keymaps already in use.

(keymap-set magit-review-buffer-mode-map ";" #'magit-review-dispatch)
(keymap-set magit-review-buffer-mode-map "}" #'magit-review-next-thread)
(keymap-set magit-review-buffer-mode-map "{" #'magit-review-previous-thread)

(keymap-set magit-review-edit-mode-map "C-c C-c" #'magit-review-edit-finish)
(keymap-set magit-review-edit-mode-map "C-c C-k" #'magit-review-edit-cancel)

(set-keymap-parent magit-review-list-mode-map tabulated-list-mode-map)
(keymap-set magit-review-list-mode-map "RET" #'magit-review-list-visit)
(keymap-set magit-review-list-mode-map "a" #'magit-review-list-toggle-all)
(keymap-set magit-review-list-mode-map "r" #'magit-review-list-toggle-awaiting)
(keymap-set magit-review-list-mode-map "x" #'magit-review-list-toggle-resolved)

(keymap-set magit-review-view-mode-map "r" #'magit-review-reply)
(keymap-set magit-review-view-mode-map "x" #'magit-review-toggle-resolved)
(keymap-set magit-review-view-mode-map "e" #'magit-review-edit)
(keymap-set magit-review-view-mode-map "k" #'magit-review-delete)
(keymap-set magit-review-view-mode-map "w" #'magit-review-copy-comment)
(keymap-set magit-review-view-mode-map "o" #'magit-review-open-link)
(keymap-set magit-review-view-mode-map "RET" #'magit-review-open-link)
(keymap-set magit-review-view-mode-map "n" #'magit-review-view-next-comment)
(keymap-set magit-review-view-mode-map "p" #'magit-review-view-previous-comment)
(keymap-set magit-review-view-mode-map "g" #'magit-review-view-refresh)
(keymap-set magit-review-view-mode-map "q" #'magit-review-view-quit)

(keymap-set magit-review-link-map "<mouse-1>" #'magit-review-follow-link-at-mouse)
(keymap-set magit-review-link-map "<mouse-2>" #'magit-review-follow-link-at-mouse)
(keymap-set magit-review-link-map "RET" #'magit-review-follow-link-at-point)
(keymap-set magit-review-header-map "<mouse-1>" #'magit-review-view-thread-at-mouse)
(keymap-set magit-review-header-map "<mouse-2>" #'magit-review-view-thread-at-mouse)

;;;###autoload
(defun magit-review-reload ()
  "Reload magit-review into the running Emacs.
Use this after editing the package or `straight-rebuild-package': it
loads the newest of each file's source and byte-code, then re-renders
all open Magit and thread buffers with the new code."
  (interactive)
  (let ((load-prefer-newer t))
    (load "magit-review-core" nil t)
    (load "magit-review" nil t))
  (message "magit-review reloaded"))

(defun magit-review--after-load ()
  "Drop cached state and re-render open buffers after (re)loading."
  (clrhash magit-review--count-cache)
  (magit-review-clear-store-cache)
  (setq magit-review--pending-jump nil)
  (when (bound-and-true-p magit-review-mode)
    ;; Restart the timer and re-add the hook so both use this file's code.
    (magit-review-mode 1)))

(magit-review--after-load)

(provide 'magit-review)
;;; magit-review.el ends here
