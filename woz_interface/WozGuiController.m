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
            WozGuiController.closeEngine(obj.Engine);
        end
    end

    methods (Access = private)
        % Make room for the extra controls and create the runtime components
        function buildLayout(obj)
            a = obj.App;
            fig = a.UIFigure;
            fig.AutoResizeChildren = 'off';
            extra = 150;
            fig.Position(4) = fig.Position(4) + extra;
            moved = {a.WizardofOzControllerLabel, a.Panel1Dialogue, a.Panel2Experiment};
            for i = 1:numel(moved)
                h = moved{i};
                h.Position(2) = h.Position(2) + extra;
            end

            % Panel 1: what the waiter says, state title, intent buttons (pool of 8)
            a.CurrentdialogueTextArea.Editable = 'off';
            obj.StateTitleLabel = uilabel(a.Panel1Dialogue, 'WordWrap','on', ...
                'VerticalAlignment','top', 'FontSize',12, 'Position',[10 263 283 40], 'Text','');
            a.CustomerWaiterresponsePanel.Position = [10 16 283 245];
            pool = [a.Response1Button, a.Response2Button, a.Response3Button, a.Response4Button];
            for k = 5:8
                pool(k) = uibutton(a.CustomerWaiterresponsePanel, 'push', ...
                    'HorizontalAlignment','left', 'FontSize',14);
            end
            for k = 1:8
                pool(k).Position = [10 188-(k-1)*26 262 24];
                pool(k).ButtonPushedFcn = @(~,~) obj.choose(k);
            end
            obj.ResponseButtons = pool;

            % Panel 2: status labels, log, note field
            a.CurrentstateGreetingLabel.Position(3) = 283;
            a.OSCNotconnectedLabel.Position(3) = 283;
            a.DialoguelogTextArea.Position = [10 40 283 189];
            a.DialoguelogTextArea.Editable = 'off';
            obj.NoteEditField = uieditfield(a.Panel2Experiment, 'text', ...
                'Position',[10 9 283 24], 'Placeholder','Note for log (press Enter)', ...
                'ValueChangedFcn',@(src,~) obj.addNote(src));

            % Panel 3: actions and avatar gestures
            obj.PanelControls = uipanel(fig, 'Title','Panel 3 - Controls', ...
                'FontSize',16, 'Position',[11 7 620 142]);
            x = [10 160 310 460];
            actions = {'Fallback (F)','fallback'; 'Replay (R)','replay'; 'Stop (S)','stop'; 'Undo (Bksp)','undo'};
            btn = matlab.ui.control.Button.empty;
            for i = 1:4
                btn(end+1) = uibutton(obj.PanelControls, 'push', 'Text',actions{i,1}, ...
                    'Position',[x(i) 78 140 28], 'ButtonPushedFcn',@(~,~) obj.act(actions{i,2})); %#ok<AGROW>
            end
            btn(1).BackgroundColor = [1 .85 .6]; btn(1).FontColor = [0 0 0];
            for k = 1:numel(obj.G)
                row = 44 - 34*(k > 4);  col = mod(k-1,4) + 1;
                btn(end+1) = uibutton(obj.PanelControls, 'push', ...
                    'Text',sprintf('%s  %s', upper(obj.G(k).key), obj.G(k).label), ...
                    'Position',[x(col) row 140 28], 'BackgroundColor',[.88 .92 1], 'FontColor',[0 0 0], ...
                    'ButtonPushedFcn',@(~,~) obj.doGesture(obj.G(k).name)); %#ok<AGROW>
            end
            obj.ControlButtons = btn;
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
            WozGuiController.closeEngine(obj.Engine);    % end a previous session (own log file per session)
            obj.Engine = [];
            obj.LogLines = {};
            eng = WozEngine(cfg);
            eng.OnState  = @(~)   obj.onEngineState();
            eng.OnSaying = @(txt) obj.onEngineSaying(txt);
            eng.OnLog    = @(row) obj.onEngineLog(row);
            eng.OnLink   = @(~)   obj.onEngineLink();
            obj.Engine = eng;
            % the closure holds the engine itself, so it still works while the app is being deleted
            obj.App.UIFigure.DeleteFcn = @(~,~) WozGuiController.closeEngine(eng);
            obj.App.UIFigure.Name = ['WoZ Control - ' cfg.ParticipantID];
            obj.setControlsEnabled(true);
            eng.begin();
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
            for k = 1:numel(obj.ResponseButtons)
                if k <= numel(S.intents)
                    obj.ResponseButtons(k).Text = sprintf('%d  %s', k, S.intents(k).label);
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
        function closeEngine(eng)
            % detach the UI callbacks first, then end the session (writes "session end" to the log)
            if ~isempty(eng) && isvalid(eng)
                eng.OnState = @(~) [];  eng.OnSaying = @(~) [];
                eng.OnLog = @(~) [];    eng.OnLink = @(~) [];
                eng.close();
            end
        end

        function s = dash(x)
            if isempty(x), s = '-'; else, s = x; end
        end
    end
end
