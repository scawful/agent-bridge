;;; agent-bridge.el --- Let coding agents open files and docs in Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 scawful
;; Author: scawful
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1"))
;; Keywords: tools, convenience

;;; Commentary:

;; Agents (Claude Code, Codex, the Claude desktop app) reach Emacs through
;; the `emacs-agent' MCP server in bin/, which calls `emacsclient --eval'
;; with one JSON string.  `agent-bridge-dispatch' is the only entry point;
;; it runs a fixed set of actions and never evaluates agent-supplied Lisp.
;;
;; Actions: open (file at line), show (text or Markdown doc), diff
;; (proposed file content), url, review (plan-review), context (what you
;; are looking at), notify.
;;
;; Every request lands in `agent-bridge-inbox' (SPC o a i), so requests
;; made while you were away are still there.  Opened buffers go to a side
;; window without taking focus, unless the agent asks and
;; `agent-bridge-allow-focus' is non-nil.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'tabulated-list)
(require 'diff)

(declare-function plan-review-start "plan-review")
(declare-function markdown-mode "markdown-mode")
(declare-function markdown-view-mode "markdown-mode")
(declare-function eww "eww")

(defgroup agent-bridge nil
  "Let coding agents open files and docs in Emacs."
  :group 'tools
  :prefix "agent-bridge-")

(defcustom agent-bridge-display 'side
  "Where agent requests display.
`side': a right side window, focus stays where it is.
`other': another window, focus stays where it is.
`inbox': only record the request; open it from the inbox."
  :type '(choice (const side) (const other) (const inbox)))

(defcustom agent-bridge-allow-focus t
  "When non-nil, an agent may ask to select the window it opens."
  :type 'boolean)

(defcustom agent-bridge-url-in-emacs nil
  "When non-nil, open URLs in EWW instead of the system browser."
  :type 'boolean)

(defcustom agent-bridge-state-directory
  (expand-file-name "agent-bridge/" (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "Directory holding pending.jsonl written while Emacs was unreachable."
  :type 'directory)

(defcustom agent-bridge-max-context-chars 4000
  "Maximum characters of selected text returned by the context action."
  :type 'natnum)

(defcustom agent-bridge-notify-function #'agent-bridge-notify-default
  "Function called with a one-line summary of each request."
  :type 'function)

(defface agent-bridge-new '((t :inherit warning :weight bold))
  "Face for unseen inbox requests.")

(cl-defstruct (agent-bridge-request (:constructor agent-bridge--request-create)
                                    (:copier nil))
  id time agent action target reason payload buffer (seen nil))

(defvar agent-bridge--requests nil
  "Inbox requests, newest first.")

(defvar agent-bridge--counter 0
  "Request id counter.")

;;;; Helpers

(defun agent-bridge--get (payload key)
  "Return KEY from PAYLOAD (an alist from JSON)."
  (alist-get key payload))

(defun agent-bridge--agent-label (payload)
  "Return a short label for the agent that sent PAYLOAD."
  (let ((agent (or (agent-bridge--get payload 'agent) "agent")))
    (if-let ((cwd (agent-bridge--get payload 'cwd)))
        (format "%s@%s" agent (file-name-nondirectory (directory-file-name cwd)))
      agent)))

(defun agent-bridge-notify-default (text)
  "Show TEXT in the echo area."
  (message "%s" text))

(defun agent-bridge--display (buffer focus)
  "Display BUFFER according to `agent-bridge-display'.  FOCUS selects it."
  (unless (eq agent-bridge-display 'inbox)
    (let ((window (display-buffer
                   buffer
                   (if (eq agent-bridge-display 'side)
                       '((display-buffer-reuse-window display-buffer-in-side-window)
                         (side . right) (slot . 1) (window-width . 0.45))
                     '((display-buffer-reuse-window display-buffer-pop-up-window)
                       (inhibit-same-window . t))))))
      (when (and window focus agent-bridge-allow-focus)
        (select-frame-set-input-focus (window-frame window))
        (select-window window))
      window)))

(defun agent-bridge--record (payload action target buffer)
  "Add a request to the inbox and return it.
PAYLOAD is the request, ACTION its type, TARGET a label, BUFFER the result."
  (let ((request (agent-bridge--request-create
                  :id (cl-incf agent-bridge--counter)
                  :time (current-time)
                  :agent (agent-bridge--agent-label payload)
                  :action action
                  :target target
                  :reason (agent-bridge--get payload 'reason)
                  :payload payload
                  :buffer buffer)))
    (push request agent-bridge--requests)
    (funcall agent-bridge-notify-function
             (format "[%s] %s %s%s" (agent-bridge-request-agent request) action target
                     (if-let ((reason (agent-bridge-request-reason request)))
                         (concat ": " reason) "")))
    (agent-bridge--refresh-inbox)
    request))

(defun agent-bridge--expand (payload)
  "Return the absolute path named in PAYLOAD."
  (let ((path (or (agent-bridge--get payload 'path) (user-error "Missing path"))))
    (expand-file-name path (or (agent-bridge--get payload 'cwd) default-directory))))

;;;; Actions

(defun agent-bridge--open (payload)
  "Open the file in PAYLOAD at its line."
  (let* ((file (agent-bridge--expand payload))
         (line (agent-bridge--get payload 'line))
         (column (agent-bridge--get payload 'column)))
    (unless (file-exists-p file)
      (error "No such file: %s" file))
    (let ((buffer (find-file-noselect file)))
      (when line
        (with-current-buffer buffer
          (goto-char (point-min))
          (forward-line (1- line))
          (when column (move-to-column (max 0 (1- column))))
          (when-let ((window (get-buffer-window buffer t)))
            (set-window-point window (point)))))
      (let ((window (agent-bridge--display buffer (agent-bridge--get payload 'focus))))
        (when (and window line)
          (set-window-point window (with-current-buffer buffer (point)))
          (with-selected-window window (recenter))))
      (agent-bridge--record payload 'open
                            (format "%s%s" (abbreviate-file-name file) (if line (format ":%d" line) ""))
                            buffer)
      (format "Opened %s%s" file (if line (format " at line %d" line) "")))))

(defun agent-bridge--doc-mode (format)
  "Enable a major mode for FORMAT in the current buffer."
  (pcase format
    ("org" (org-mode))
    ((or "markdown" "md")
     (cond ((fboundp 'markdown-view-mode) (markdown-view-mode))
           ((fboundp 'markdown-mode) (markdown-mode))
           (t (text-mode))))
    (_ (text-mode))))

(defun agent-bridge--show (payload)
  "Show the text document in PAYLOAD."
  (let* ((title (or (agent-bridge--get payload 'title) "note"))
         (buffer (get-buffer-create (format "*agent: %s*" title))))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (or (agent-bridge--get payload 'content) ""))
        (agent-bridge--doc-mode (or (agent-bridge--get payload 'format) "markdown"))
        (goto-char (point-min))
        (setq buffer-read-only t)
        (setq-local header-line-format
                    (format " From %s%s" (agent-bridge--agent-label payload)
                            (if-let ((reason (agent-bridge--get payload 'reason)))
                                (concat " · " reason) "")))
        (local-set-key (kbd "q") #'quit-window)))
    (agent-bridge--display buffer (agent-bridge--get payload 'focus))
    (agent-bridge--record payload 'show title buffer)
    (format "Showing %s" (buffer-name buffer))))

(defun agent-bridge--diff (payload)
  "Show a diff between a file and proposed content in PAYLOAD."
  (let* ((file (agent-bridge--expand payload))
         (proposed (make-temp-file "agent-proposed-" nil
                                   (concat "." (or (file-name-extension file) "txt"))
                                   (or (agent-bridge--get payload 'content)
                                       (user-error "Missing content"))))
         (buffer (diff-no-select (if (file-exists-p file) file null-device) proposed nil t
                                 (get-buffer-create
                                  (format "*agent diff: %s*" (file-name-nondirectory file))))))
    (agent-bridge--display buffer (agent-bridge--get payload 'focus))
    (agent-bridge--record payload 'diff (abbreviate-file-name file) buffer)
    (format "Showing diff for %s (proposed copy: %s)" file proposed)))

(defun agent-bridge--url (payload)
  "Open the URL in PAYLOAD."
  (let ((url (or (agent-bridge--get payload 'url) (user-error "Missing url"))))
    (unless (string-match-p "\\`https?://" url)
      (error "Only http(s) URLs are allowed: %s" url))
    (if agent-bridge-url-in-emacs
        (save-selected-window (eww url))
      (browse-url url))
    (agent-bridge--record payload 'url url nil)
    (format "Opened %s" url)))

(defun agent-bridge--review (payload)
  "Queue the plan in PAYLOAD for review, opening it in plan-review."
  (let ((file (agent-bridge--expand payload)))
    (unless (file-exists-p file) (error "No such file: %s" file))
    (let ((buffer (find-file-noselect file)))
      (agent-bridge--record payload 'review (abbreviate-file-name file) buffer)
      (when (and (agent-bridge--get payload 'focus) agent-bridge-allow-focus
                 (require 'plan-review nil t))
        (select-frame-set-input-focus (selected-frame))
        (plan-review-start file))
      (format "Added %s to the review inbox" file))))

(defun agent-bridge--context (_payload)
  "Return what the user is looking at, as an alist."
  (let* ((window (frame-selected-window (selected-frame)))
         (buffer (window-buffer window)))
    (with-current-buffer buffer
      `((buffer . ,(buffer-name))
        (file . ,(or buffer-file-name :null))
        (mode . ,(symbol-name major-mode))
        (line . ,(line-number-at-pos (window-point window)))
        (selection . ,(if (use-region-p)
                          (let ((text (buffer-substring-no-properties (region-beginning) (region-end))))
                            (substring text 0 (min (length text) agent-bridge-max-context-chars)))
                        :null))
        (visible_files . ,(vconcat
                           (delete-dups
                            (delq nil (mapcar (lambda (w) (buffer-file-name (window-buffer w)))
                                              (window-list-1 nil 'nomini t))))))))))

(defun agent-bridge--notify (payload)
  "Record the message in PAYLOAD."
  (let ((text (or (agent-bridge--get payload 'message) (user-error "Missing message"))))
    (agent-bridge--record payload 'notify (truncate-string-to-width text 60 nil nil "…") nil)
    "Delivered"))

(defconst agent-bridge--actions
  '(("open" . agent-bridge--open)
    ("show" . agent-bridge--show)
    ("diff" . agent-bridge--diff)
    ("url" . agent-bridge--url)
    ("review" . agent-bridge--review)
    ("context" . agent-bridge--context)
    ("notify" . agent-bridge--notify))
  "Action name to handler.")

;;;###autoload
(defun agent-bridge-dispatch (json)
  "Run the agent request encoded in JSON and return a JSON reply."
  (condition-case err
      (let* ((payload (json-parse-string json :object-type 'alist :null-object nil
                                         :false-object nil))
             (action (agent-bridge--get payload 'action))
             (handler (or (cdr (assoc action agent-bridge--actions))
                          (error "Unknown action: %s" action)))
             (result (funcall handler payload)))
        (json-serialize `((ok . t) (result . ,result)) :null-object :null :false-object :false))
    (error (json-serialize `((ok . :false) (error . ,(error-message-string err)))
                           :null-object :null :false-object :false))))

;;;###autoload
(defun agent-bridge-import-pending ()
  "Replay requests that agents queued while Emacs was unreachable."
  (interactive)
  (let ((file (expand-file-name "pending.jsonl" agent-bridge-state-directory)))
    (when (file-exists-p file)
      (let ((lines (with-temp-buffer
                     (insert-file-contents file)
                     (split-string (buffer-string) "\n" t))))
        (delete-file file)
        (dolist (line lines)
          (let ((payload (ignore-errors (json-parse-string line :object-type 'alist))))
            ;; Record only; do not pop windows for stale requests.
            (when payload
              (let ((agent-bridge-display 'inbox))
                (ignore-errors (agent-bridge-dispatch line))))))
        (when lines
          (message "agent-bridge: %d request%s arrived while Emacs was away. SPC o a i to see them."
                   (length lines) (if (= (length lines) 1) "" "s")))))))

;;;; Inbox

(defvar agent-bridge-inbox-buffer-name "*Agent Inbox*"
  "Name of the inbox buffer.")

(defvar agent-bridge-inbox-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map tabulated-list-mode-map)
    (define-key map (kbd "RET") #'agent-bridge-inbox-visit)
    (define-key map "D" #'agent-bridge-inbox-clear-seen)
    (define-key map "r" #'revert-buffer)
    map)
  "Keymap for `agent-bridge-inbox-mode'.")

(define-derived-mode agent-bridge-inbox-mode tabulated-list-mode "Agent-Inbox"
  "Requests from coding agents.
\\{agent-bridge-inbox-mode-map}"
  (setq tabulated-list-format [(" " 1 nil) ("Time" 6 nil) ("Agent" 26 t) ("Action" 7 t)
                               ("Target" 48 t) ("Reason" 0 nil)]
        tabulated-list-padding 1)
  (add-hook 'tabulated-list-revert-hook #'agent-bridge--inbox-entries nil t)
  (tabulated-list-init-header))

(defun agent-bridge--inbox-entries ()
  "Recompute inbox entries."
  (setq tabulated-list-entries
        (mapcar (lambda (request)
                  (list (agent-bridge-request-id request)
                        (vector (if (agent-bridge-request-seen request) ""
                                  (propertize "●" 'face 'agent-bridge-new))
                                (format-time-string "%H:%M" (agent-bridge-request-time request))
                                (agent-bridge-request-agent request)
                                (symbol-name (agent-bridge-request-action request))
                                (or (agent-bridge-request-target request) "")
                                (or (agent-bridge-request-reason request) ""))))
                agent-bridge--requests)))

(defun agent-bridge--refresh-inbox ()
  "Refresh the inbox when it is visible."
  (when-let ((buffer (get-buffer agent-bridge-inbox-buffer-name)))
    (when (get-buffer-window buffer t)
      (with-current-buffer buffer
        (agent-bridge--inbox-entries)
        (tabulated-list-print t)))))

;;;###autoload
(defun agent-bridge-inbox ()
  "Show requests from coding agents."
  (interactive)
  (agent-bridge-import-pending)
  (let ((buffer (get-buffer-create agent-bridge-inbox-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'agent-bridge-inbox-mode) (agent-bridge-inbox-mode))
      (agent-bridge--inbox-entries)
      (tabulated-list-print t))
    (pop-to-buffer buffer)))

(defun agent-bridge-inbox-visit ()
  "Open the request on the current line."
  (interactive)
  (let* ((id (or (tabulated-list-get-id) (user-error "No request here")))
         (request (seq-find (lambda (r) (= (agent-bridge-request-id r) id)) agent-bridge--requests))
         (payload (agent-bridge-request-payload request))
         (buffer (agent-bridge-request-buffer request)))
    (setf (agent-bridge-request-seen request) t)
    (pcase (agent-bridge-request-action request)
      ('review (if (require 'plan-review nil t)
                   (plan-review-start (agent-bridge--expand payload))
                 (find-file (agent-bridge--expand payload))))
      ('url (browse-url (agent-bridge--get payload 'url)))
      ('notify (message "%s" (agent-bridge--get payload 'message)))
      (_ (if (buffer-live-p buffer)
             (pop-to-buffer buffer)
           (when (agent-bridge--get payload 'path)
             (find-file (agent-bridge--expand payload)))))))
  (agent-bridge--refresh-inbox))

(defun agent-bridge-inbox-clear-seen ()
  "Remove seen requests from the inbox."
  (interactive)
  (setq agent-bridge--requests (seq-remove #'agent-bridge-request-seen agent-bridge--requests))
  (revert-buffer))

(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'agent-bridge-inbox-mode 'emacs)))

(provide 'agent-bridge)
;;; agent-bridge.el ends here
