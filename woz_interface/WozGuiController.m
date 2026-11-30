classdef WozGuiController < handle
%WOZGUICONTROLLER Connects WizardOfOzGUI.mlapp (layout from App Designer) to WozEngine.
%
%   Start the app with  runWizardOfOzGUI  (not by running the .mlapp directly).
%
%   The .mlapp holds only the layout, so it can be edited and saved in App Designer
%   without losing any logic: App Designer rewrites the code inside the .mlapp on save,
%   which would delete code added there. All behaviour lives in this file and in
%   WozEngine.m instead. This class
%     - makes room for and creates the extra controls (intent button pool, state title,
%       note field, Panel 3 with Fallback/Replay/Stop/Undo and the gestures),
%     - assigns the callbacks of the existing components (Start, Reset, key presses),
%     - forwards engine events (state, saying, log, UE5 link) to the labels and text areas.
%
%   Components it relies on (must keep these names in the .mlapp): UIFigure,
%   WizardofOzControllerLabel, Panel1Dialogue, Panel2Experiment, CurrentdialogueTextArea,
%   CustomerWaiterresponsePanel, Response1Button..Response4Button, StartExperimentButton,
%   ResetButton, CurrentstateGreetingLabel, OSCNotconnectedLabel, DialoguelogTextArea.

    properties (SetAccess = private)
        App                     % WizardOfOzGUI instance
        Engine                  % WozEngine of the running session ([] before Start Experiment)
        Cfg                     % options from WozEngine.defaultConfig
        G                       % gesture list
    end

    properties (Access = private)
        LogLines = {}           % lines shown in the dialogue log (newest first)
        ResponseButtons         % intent button pool: Response1-4Button + 4 created here
        ControlButtons          % Fallback / Replay / Stop / Undo + gesture buttons
        StateTitleLabel
        NoteEditField
        PanelControls
        PanelMsLog              % "MatStreamer log" panel (only with Backend 'matstreamer')
        MsLogArea
        MsLines = {}            % mat_streamer log lines shown (newest first)
        MsTimer = []            % polls GET /logs once a second
        MsMode = false
        LblCurrent              % static labels of the .mlapp that relayout() has to move
        LblExperiment
        LblLog
    end

    methods
        function obj = WozGuiController(app, varargin)
            % Options: same name/value pairs as WoZControl, e.g. 'ParticipantID','P01','UE5Port',7000
            obj.App = app;
            obj.Cfg = WozEngine.defaultConfig(varargin{:});
            obj.G = WozEngine.gestureList();
            obj.buildLayout();
            app.StartExperimentButton.ButtonPushedFcn = @(~,~) obj.startExperiment();
            app.ResetButton.ButtonPushedFcn = @(~,~) obj.resetDialogue();
            app.UIFigure.WindowKeyPressFcn = @(~,evt) obj.onKey(evt);
            obj.showIdle();
        end

        function delete(obj)
            WozGuiController.closeEngine(obj.Engine, obj.MsTimer);
        end
    end

    methods (Access = private)
        % Create the extra controls; relayout() then positions everything from the window size
        function buildLayout(obj)
            a = obj.App;
            fig = a.UIFigure;
            obj.MsMode = strcmp(obj.Cfg.Backend, 'matstreamer');
            fig.AutoResizeChildren = 'off';
            fig.Resize = 'on';
            fig.Position(4) = fig.Position(4) + 150;          % room for Panel 3
            if obj.MsMode, fig.Position(3) = fig.Position(3) + 330; end   % third column: MatStreamer log
            obj.LblCurrent    = findobj(a.Panel1Dialogue,   'Type','uilabel', 'Text','Current dialogue');
            obj.LblExperiment = findobj(a.Panel2Experiment, 'Type','uilabel', 'Text','Experiment controls');
            obj.LblLog        = findobj(a.Panel2Experiment, 'Type','uilabel', 'Text','Dialogue log');

            % Panel 1: what the waiter says, state title, waiter response buttons (pool of 8)
            a.CurrentdialogueTextArea.Editable = 'off';
            a.CustomerWaiterresponsePanel.Title = 'Waiter response (avatar says)';
            obj.StateTitleLabel = uilabel(a.Panel1Dialogue, 'WordWrap','on', ...
                'VerticalAlignment','top', 'FontSize',12, 'Text','');
            pool = [a.Response1Button, a.Response2Button, a.Response3Button, a.Response4Button];
            for k = 5:8
                pool(k) = uibutton(a.CustomerWaiterresponsePanel, 'push', 'HorizontalAlignment','left');
            end
            for k = 1:8
                pool(k).FontSize = 11;
                pool(k).ButtonPushedFcn = @(~,~) obj.choose(k);
            end
            obj.ResponseButtons = pool;

            % Panel 2: status labels, log, note field
            a.DialoguelogTextArea.Editable = 'off';
            obj.NoteEditField = uieditfield(a.Panel2Experiment, 'text', ...
                'Placeholder','Note for log (press Enter)', ...
                'ValueChangedFcn',@(src,~) obj.addNote(src));

            % Panel 3: actions and avatar gestures
            obj.PanelControls = uipanel(fig, 'Title','Panel 3 - Controls', 'FontSize',16);
            actions = {'Fallback (F)','fallback'; 'Replay (R)','replay'; 'Stop (S)','stop'; 'Undo (Bksp)','undo'};
            btn = matlab.ui.control.Button.empty;
            for i = 1:4
                btn(end+1) = uibutton(obj.PanelControls, 'push', 'Text',actions{i,1}, ...
                    'ButtonPushedFcn',@(~,~) obj.act(actions{i,2})); %#ok<AGROW>
            end
            btn(1).BackgroundColor = [1 .85 .6]; btn(1).FontColor = [0 0 0];
            for k = 1:numel(obj.G)
                btn(end+1) = uibutton(obj.PanelControls, 'push', ...
                    'Text',sprintf('%s  %s', upper(obj.G(k).key), obj.G(k).label), ...
                    'BackgroundColor',[.88 .92 1], 'FontColor',[0 0 0], ...
                    'ButtonPushedFcn',@(~,~) obj.doGesture(obj.G(k).name)); %#ok<AGROW>
            end
            obj.ControlButtons = btn;

            % Panel 4: mat_streamer's own log (MatStreamer mode only)
            if obj.MsMode
                obj.PanelMsLog = uipanel(fig, 'Title','MatStreamer log', 'FontSize',16);
                obj.MsLogArea = uitextarea(obj.PanelMsLog, 'Editable','off', 'FontSize',11, ...
                    'Value',{'Shows the log of mat_streamer (GET /logs)'});
            end

            % relayout() positions everything itself: stop the panels from also rescaling their children
            allPanels = [a.Panel1Dialogue, a.Panel2Experiment, a.CustomerWaiterresponsePanel, obj.PanelControls];
            if obj.MsMode, allPanels(end+1) = obj.PanelMsLog; end
            set(allPanels, 'AutoResizeChildren', 'off');
            fig.SizeChangedFcn = @(~,~) obj.relayout();
            obj.relayout();
        end

        % Position everything from the current window size (called on every resize)
        function relayout(obj)
            a = obj.App;
            fig = a.UIFigure;
            if ~isvalid(fig), return; end
            W = max(fig.Position(3), 560);  H = max(fig.Position(4), 520);
            m = 11; gap = 12; p3h = 142; top = 52;
            ncol = 2 + obj.MsMode;
            pw = floor((W - 2*m - (ncol-1)*gap) / ncol);
            py = p3h + 15;  ph = H - py - top;
            cw = pw - 21;   ih = ph - 30;                      % usable width / height inside a panel

            a.WizardofOzControllerLabel.Position = [max((W-277)/2,0) H-46 277 32];
            obj.PanelControls.Position = [m 7 W-2*m p3h];
            panels = {a.Panel1Dialogue, a.Panel2Experiment};
            if obj.MsMode, panels{3} = obj.PanelMsLog; end
            for i = 1:ncol
                panels{i}.Position = [m + (i-1)*(pw+gap), py, pw, ph];
            end

            % Panel 1
            obj.LblCurrent.Position = [11 ih-23 cw 23];
            a.CurrentdialogueTextArea.Position = [10 ih-85 cw 62];
            obj.StateTitleLabel.Position = [10 ih-128 cw 40];
            rp = a.CustomerWaiterresponsePanel;
            rp.Position = [10 16 cw max(ih-146,60)];
            rih = rp.Position(4) - 28;                         % inside the response panel
            bh = min(max(floor(rih/8.5), 16), 34);
            for k = 1:8
                obj.ResponseButtons(k).Position = [10 rih-5-bh-(k-1)*(bh+2) max(cw-21,40) bh];
            end

            % Panel 2
            obj.LblExperiment.Position = [7 ih-22 cw 22];
            a.CurrentstateGreetingLabel.Position = [7 ih-45 cw 22];
            a.OSCNotconnectedLabel.Position = [7 ih-67 cw 22];
            a.StartExperimentButton.Position = [7 ih-102 cw+6 28];
            a.ResetButton.Position = [7 ih-134 cw+6 28];
            obj.LblLog.Position = [11 ih-162 cw 23];
            a.DialoguelogTextArea.Position = [10 40 cw max(ih-202,40)];
            obj.NoteEditField.Position = [10 9 cw 24];

            % Panel 3: 4 columns that share the width
            pw3 = W - 2*m;  bw = max(floor((pw3 - 20 - 3*10) / 4), 60);
            for i = 1:numel(obj.ControlButtons)
                if i <= 4, row = 78; col = i; else, k = i-4; row = 44 - 34*(k > 4); col = mod(k-1,4) + 1; end
                obj.ControlButtons(i).Position = [10 + (col-1)*(bw+10), row, bw, 28];
            end

            % Panel 4
            if obj.MsMode
                obj.MsLogArea.Position = [10 10 cw max(ih-20,40)];
            end
        end

        % Before "Start Experiment": nothing to click yet
        function showIdle(obj)
            a = obj.App;
            set(obj.ResponseButtons, 'Visible','off');
            obj.StateTitleLabel.Text = 'Press "Start Experiment" to begin.';
            a.CurrentstateGreetingLabel.Text = 'Current state: -';
            a.CurrentdialogueTextArea.Value = {'Shows what the avatar is saying'};
            a.DialoguelogTextArea.Value = {'Shows the whole log'};
            if strcmp(obj.Cfg.Backend, 'matstreamer')
                a.OSCNotconnectedLabel.Text = sprintf('MatStreamer: not connected  %s:%d  %s', ...
                    obj.Cfg.MSHost, obj.Cfg.MSPort, obj.Cfg.Character);
            elseif obj.Cfg.UE5Port <= 0
                a.OSCNotconnectedLabel.Text = 'UE5: off (local audio)';
            else
                a.OSCNotconnectedLabel.Text = sprintf('UE5: not connected  %s:%d', obj.Cfg.UE5Host, obj.Cfg.UE5Port);
            end
            obj.setControlsEnabled(false);
        end

        function setControlsEnabled(obj, tf)
            set([obj.ControlButtons, obj.ResponseButtons, obj.App.ResetButton], 'Enable', tf);
            obj.NoteEditField.Enable = tf;
        end

        % ----- actions: forward to the engine -----
        function startExperiment(obj)
            cfg = obj.Cfg;
            if isempty(cfg.ParticipantID)
                pid = inputdlg('Participant ID:', 'WoZ session', 1, {'P01'});
                if isempty(pid), return; end
                cfg.ParticipantID = pid{1};
            end
            WozGuiController.closeEngine(obj.Engine, obj.MsTimer);   % end a previous session (own log file per session)
            obj.Engine = [];  obj.MsTimer = [];
            obj.LogLines = {};  obj.MsLines = {};
            if obj.MsMode, obj.MsLogArea.Value = {''}; end
            eng = WozEngine(cfg);
            eng.OnState  = @(~)   obj.onEngineState();
            eng.OnSaying = @(txt) obj.onEngineSaying(txt);
            eng.OnLog    = @(row) obj.onEngineLog(row);
            eng.OnLink   = @(~)   obj.onEngineLink();
            obj.Engine = eng;
            if obj.MsMode
                obj.MsTimer = timer('ExecutionMode','fixedSpacing', 'Period',1, 'BusyMode','drop', ...
                    'TimerFcn',@(~,~) obj.pollMsLog());
            end
            % the closure holds engine and timer themselves, so it still works while the app is being deleted
            tmr = obj.MsTimer;
            obj.App.UIFigure.DeleteFcn = @(~,~) WozGuiController.closeEngine(eng, tmr);
            obj.App.UIFigure.Name = ['WoZ Control - ' cfg.ParticipantID];
            obj.setControlsEnabled(true);
            eng.begin();
            if ~isempty(obj.MsTimer), start(obj.MsTimer); end
            eng.restart();                               % waiter: "Are you ready to order?"
        end

        function resetDialogue(obj)
            if ~isempty(obj.Engine), obj.Engine.restart(); end
        end

        function choose(obj, k)
            if ~isempty(obj.Engine), obj.Engine.choose(k); end
        end

        function act(obj, name)
            if ~isempty(obj.Engine), obj.Engine.(name)(); end
        end

        function doGesture(obj, name)
            if ~isempty(obj.Engine), obj.Engine.gesture(name); end
        end

        function addNote(obj, src)
            if ~isempty(obj.Engine) && ~isempty(src.Value)
                obj.Engine.note(src.Value);
                src.Value = '';
            end
        end

        function onKey(obj, evt)
            if isempty(obj.Engine) || isequal(obj.App.UIFigure.CurrentObject, obj.NoteEditField), return; end
            obj.Engine.handleKey(evt.Key);
        end

        % ----- engine -> UI -----
        function onEngineState(obj)
            if ~obj.alive(), return; end
            eng = obj.Engine;
            S = eng.T.states.(eng.state);
            obj.App.CurrentstateGreetingLabel.Text = sprintf('State: %s | dish: %s | drink: %s', ...
                eng.state, WozGuiController.dash(eng.dish), WozGuiController.dash(eng.drink));
            obj.StateTitleLabel.Text = S.title;
            O = eng.waiterOptions();
            for k = 1:numel(obj.ResponseButtons)
                if k <= numel(O)
                    obj.ResponseButtons(k).Text = WozGuiController.optionText(k, O(k));
                    obj.ResponseButtons(k).Tooltip = sprintf('%s\n(customer: %s -> %s)', O(k).full, O(k).customer, O(k).next);
                    obj.ResponseButtons(k).Visible = 'on';
                else
                    obj.ResponseButtons(k).Visible = 'off';
                end
            end
        end

        function onEngineSaying(obj, txt)
            if ~obj.alive(), return; end
            obj.App.CurrentdialogueTextArea.Value = {txt};
        end

        function onEngineLog(obj, r)
            if ~obj.alive(), return; end
            line = sprintf('%6s  %-9s %-12s %s', r.t, r.state, r.action, strtrim([r.detail ' ' r.clips]));
            obj.LogLines = [{line}; obj.LogLines(1:min(end,299))];
            obj.App.DialoguelogTextArea.Value = obj.LogLines;
        end

        function pollMsLog(obj)
            % mat_streamer's own log: new lines of GET /logs, newest first
            if ~obj.alive() || ~obj.MsMode, return; end
            new = obj.Engine.pollMsLogs();
            if isempty(new), return; end
            obj.MsLines = [fliplr(new)'; obj.MsLines(1:min(end,299))];
            obj.MsLogArea.Value = obj.MsLines;
        end

        function onEngineLink(obj)
            if ~obj.alive(), return; end
            lbl = obj.App.OSCNotconnectedLabel;
            [lbl.Text, lbl.FontColor] = obj.Engine.linkStatus();
        end

        function tf = alive(obj)
            tf = isvalid(obj) && ~isempty(obj.App) && isvalid(obj.App) && isvalid(obj.App.UIFigure) ...
                && ~isempty(obj.Engine);
        end
    end

    methods (Static, Access = private)
        function closeEngine(eng, tmr)
            % stop the log poller, detach the UI callbacks, then end the session (writes "session end" to the log)
            if nargin > 1 && ~isempty(tmr) && isvalid(tmr)
                stop(tmr); delete(tmr);
            end
            if ~isempty(eng) && isvalid(eng)
                eng.OnState = @(~) [];  eng.OnSaying = @(~) [];
                eng.OnLog = @(~) [];    eng.OnLink = @(~) [];
                eng.close();
            end
        end

        function s = optionText(k, o)
            % button text: waiter line shortened to fit; a single "…" means "more follows"
            % (cut text or further clips); [slot] is the choice that gets recorded
            pre = sprintf('%d  ', k);
            note = '';
            if ~isempty(o.note), note = ['  [' o.note ']']; end
            room = 46 - numel(pre) - numel(note);
            t = o.first;  cut = o.more > 0;
            if numel(t) > room, t = t(1:max(room-1,1)); cut = true; end
            if cut, t = [t '…']; end
            s = [pre t note];
        end

        function s = dash(x)
            if isempty(x), s = '-'; else, s = x; end
        end
    end
end
