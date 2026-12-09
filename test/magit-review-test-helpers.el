;;; magit-review-test-helpers.el --- Test helpers -*- lexical-binding: t; -*-

;;; Commentary:

;; Temporary git repositories isolated from the user's git config.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'magit-review-core)

(defconst magit-review-test-root
  (file-name-directory (directory-file-name
                        (file-name-directory (or load-file-name buffer-file-name))))
  "Root of the magit-review checkout.")

(defconst magit-review-test-cli
  (expand-file-name "bin/magit-review" magit-review-test-root))

(defvar magit-review-test-date 1700000000
  "Fake clock for commits, so author dates are distinct and stable.")

(defun magit-review-test-env ()
  "Return a process environment isolated from user git config."
  (append (list "GIT_CONFIG_NOSYSTEM=1"
                (concat "GIT_CONFIG_GLOBAL=" null-device)
                "GIT_AUTHOR_NAME=Tester" "GIT_AUTHOR_EMAIL=tester@example.com"
                "GIT_COMMITTER_NAME=Tester" "GIT_COMMITTER_EMAIL=tester@example.com"
                "MAGIT_REVIEW_AUTHOR=" "MAGIT_REVIEW_DIR=" "MAGIT_REVIEW_DEFAULT_DIR=")
          process-environment))

(defmacro magit-review-test-with-repo (&rest body)
  "Run BODY in a fresh git repository bound to `default-directory'."
  (declare (indent 0) (debug t))
  `(let* ((dir (file-name-as-directory (make-temp-file "magit-review-test" t)))
          (default-directory dir)
          (process-environment (magit-review-test-env))
          (magit-review-test-date 1700000000))
     (unwind-protect
         (progn
           (magit-review-test-git "init" "-q" "-b" "main")
           (magit-review-test-git "config" "user.name" "Tester")
           (magit-review-test-git "config" "user.email" "tester@example.com")
           (magit-review-test-git "config" "commit.gpgsign" "false")
           ,@body)
       (delete-directory dir t))))

(defun magit-review-test-git (&rest args)
  "Run git ARGS in `default-directory', return trimmed stdout, fail loudly."
  (with-temp-buffer
    (let* ((process-environment
            (append (list (format "GIT_AUTHOR_DATE=@%d +0000" magit-review-test-date)
                          (format "GIT_COMMITTER_DATE=@%d +0000" magit-review-test-date))
                    process-environment))
           (code (apply #'call-process "git" nil t nil args)))
      (unless (eq code 0)
        (error "git %S failed: %s" args (buffer-string)))
      (string-trim (buffer-string)))))

(defun magit-review-test-write (file content)
  "Write CONTENT to FILE in the current repository."
  (make-directory (file-name-directory (expand-file-name file)) t)
  (with-temp-file file (insert content)))

(defun magit-review-test-lines (&rest lines)
  "Return LINES joined with newlines plus a final newline."
  (concat (string-join lines "\n") "\n"))

(defun magit-review-test-commit (message &rest files)
  "Write FILES (alternating name and content) and commit with MESSAGE.
Return the new commit id."
  (cl-incf magit-review-test-date 60)
  (while files
    (magit-review-test-write (pop files) (pop files)))
  (magit-review-test-git "add" "-A")
  (magit-review-test-git "commit" "-q" "-m" message)
  (magit-review-test-git "rev-parse" "HEAD"))

(defun magit-review-test-amend (&rest files)
  "Write FILES and amend HEAD, keeping the message.  Return the new id."
  (cl-incf magit-review-test-date 60)
  (while files
    (magit-review-test-write (pop files) (pop files)))
  (magit-review-test-git "add" "-A")
  (magit-review-test-git "commit" "-q" "--amend" "--no-edit")
  (magit-review-test-git "rev-parse" "HEAD"))

(defun magit-review-test-cli (&rest args)
  "Run the CLI with ARGS.  Return (EXIT STDOUT STDERR)."
  (let ((errfile (make-temp-file "mr-err")))
    (unwind-protect
        (with-temp-buffer
          (let* ((coding-system-for-read 'utf-8)
                 (code (apply #'call-process magit-review-test-cli nil (list t errfile) nil args)))
            (list code (buffer-string)
                  (with-temp-buffer (insert-file-contents errfile) (buffer-string)))))
      (delete-file errfile))))

(defun magit-review-test-cli-ok (&rest args)
  "Run the CLI with ARGS, assert success and return stdout."
  (pcase-let ((`(,code ,out ,err) (apply #'magit-review-test-cli args)))
    (unless (eq code 0)
      (error "CLI %S failed (%s): %s%s" args code out err))
    out))

(defun magit-review-test-cli-json (&rest args)
  "Run the CLI with ARGS and --json, return the decoded output."
  (magit-review-json-decode (apply #'magit-review-test-cli-ok "--json" args)))

(defun magit-review-test-threads (&optional key)
  "Return threads of review KEY (default HEAD's) in the current repo."
  (plist-get (magit-review-read default-directory
                                (or key (magit-review-test-git "rev-parse" "HEAD")))
             :threads))

(provide 'magit-review-test-helpers)
;;; magit-review-test-helpers.el ends here
