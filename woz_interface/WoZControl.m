function app = WoZControl(varargin)
%WOZCONTROL Wizard-of-Oz control interface for the restaurant dialogue.
%
%   WoZControl                                   % local test: audio played by MATLAB
%   WoZControl('UE5Port',7000)                   % UE5 mode: UE5 plays audio + animation
%
%   The wizard listens to the participant and clicks the matching customer
%   intent. The GUI sends the waiter clip(s) to UE5 (and/or plays them locally),
%   moves to the next dialogue state and logs every action with timestamps.
%
%   Audio output ('AudioOutput'):
%     'matlab' - MATLAB plays audio/<clipID>.wav (TTS fallback: say on macOS, SAPI on Windows)
%     'ue5'    - MATLAB only sends commands; UE5 plays voice + face + body (default if UE5Port>0)
%     'both'   - both (debugging only; audio will be doubled)
%
%   TCP protocol: UE5 is the TCP server on UE5Host:UE5Port, MATLAB connects as client
%   (tcpclient = base MATLAB, no toolbox). One JSON object per line ("\n"-terminated).
%     MATLAB -> UE5
%       {"event":"play",    "clip":"W06_special","seq":12,"state":"ORDER",...}
%       {"event":"stop",    "seq":13}
%       {"event":"gesture", "name":"nod","seq":14}
%       {"event":"ping",    "seq":15}
%     UE5 -> MATLAB (same connection)
%       {"event":"started", "clip":"W06_special","seq":12}   optional
%       {"event":"done",    "clip":"W06_special","seq":12}   required: triggers next queued clip
%       {"event":"pong",    "seq":15}
%     If no "done" arrives within the expected clip duration + DoneTimeout seconds,
%     the next clip is sent anyway and a 'ue5_timeout' row is logged.
%
%   Keys: 1-9 intents, F fallback, R replay, S stop, Backspace undo,
%         Q W E A D Z X C = gesture buttons (in panel order).

cfg = WozEngine.defaultConfig(varargin{:});
if isempty(cfg.ParticipantID)
    pid = inputdlg('Participant ID:','WoZ session',1,{'P01'});
    if isempty(pid), pid = {'P00'}; end
    cfg.ParticipantID = pid{1};
end
eng = WozEngine(cfg);       % all dialogue / playback / UE5 / logging logic lives in WozEngine.m
G = eng.G;

% ---------------- UI ----------------
fig = uifigure('Name',['WoZ Control - ' cfg.ParticipantID],'Position',[60 60 1250 720], ...
    'WindowKeyPressFcn',@onKey,'CloseRequestFcn',@onClose);
g = uigridlayout(fig,[1 2]); g.ColumnWidth = {'1x', 430};

left = uigridlayout(g,[6 1]);
left.RowHeight = {30, 50, 70, '1x', 110, 45};

top = uigridlayout(left,[1 2]); top.Padding = [0 0 0 0]; top.ColumnWidth = {'1x', 330};
lblState = uilabel(top,'FontSize',16,'FontWeight','bold');
lblUE = uilabel(top,'FontSize',12,'HorizontalAlignment','right');
lblTitle = uilabel(left,'FontSize',14,'WordWrap','on');
pnlSay = uipanel(left,'Title','Waiter is saying');
lblSay = uilabel(uigridlayout(pnlSay,[1 1]),'FontSize',14,'WordWrap','on','FontColor',[0 0.35 0.7],'Text','-');

pnlIntents = uipanel(left,'Title','Waiter response (click what the avatar should say)');
gridIntents = uigridlayout(pnlIntents,[4 3]);

pnlG = uipanel(left,'Title','Avatar gesture / expression (no speech)');
gridG = uigridlayout(pnlG,[2 ceil(numel(G)/2)]);
for gk = 1:numel(G)
    uibutton(gridG,'Text',sprintf('%s  %s',upper(G(gk).key),G(gk).label), ...
        'BackgroundColor',[.88 .92 1],'FontColor',[0 0 0],'ButtonPushedFcn',@(~,~)eng.gesture(G(gk).name));
end

bar = uigridlayout(left,[1 7]);
uibutton(bar,'Text','Fallback (F)','BackgroundColor',[1 .85 .6],'FontColor',[0 0 0],'ButtonPushedFcn',@(~,~)eng.fallback());
uibutton(bar,'Text','Replay (R)','ButtonPushedFcn',@(~,~)eng.replay());
uibutton(bar,'Text','Stop (S)','ButtonPushedFcn',@(~,~)eng.stop());
uibutton(bar,'Text','Undo (Bksp)','ButtonPushedFcn',@(~,~)eng.undo());
uibutton(bar,'Text','Start session','BackgroundColor',[.7 .95 .7],'FontColor',[0 0 0],'ButtonPushedFcn',@(~,~)eng.restart());
uibutton(bar,'Text','(Re)connect UE5','ButtonPushedFcn',@(~,~)eng.connect());
lblSlots = uilabel(bar,'Text','');

right = uigridlayout(g,[3 1]); right.RowHeight = {'1x', 30, 30};
tbl = uitable(right,'ColumnName',{'t [s]','state','action','detail','lat [ms]'}, ...
    'ColumnWidth',{50,70,85,'auto',55},'Data',cell(0,5));
edtNote = uieditfield(right,'Placeholder','Note for log (press Enter)', ...
    'ValueChangedFcn',@(s,~)addNote(s));
uilabel(right,'Text',['Log: ' eng.logFile],'FontSize',10);

eng.OnState  = @(~) renderState();
eng.OnSaying = @(txt) setText(lblSay, txt);
eng.OnLog    = @(row) addRow(row);
eng.OnLink   = @(~) updateUELabel();
eng.begin();

app.fig = fig; app.tree = eng.T; app.logFile = eng.logFile; app.cfg = cfg; app.engine = eng;

% ================= UI glue =================
    function renderState()
        if ~isvalid(fig), return; end
        S = eng.T.states.(eng.state);
        lblState.Text = ['State: ' eng.state];
        lblTitle.Text = S.title;
        lblSlots.Text = sprintf('dish: %s | drink: %s', dash(eng.dish), dash(eng.drink));
        delete(gridIntents.Children);
        n = numel(S.intents);
        gridIntents.RowHeight = repmat({'1x'},1,max(1,ceil(n/3)));
        O = eng.waiterOptions();
        for ii = 1:n
            txt = O(ii).full;
            if ~isempty(O(ii).note), txt = sprintf('%s  [%s]', txt, O(ii).note); end
            uibutton(gridIntents,'Text',sprintf('%d  %s',ii,txt), ...
                'FontSize',13,'WordWrap','on', ...
                'Tooltip',sprintf('customer: %s -> %s',O(ii).customer,O(ii).next), ...
                'ButtonPushedFcn',@(~,~)eng.choose(ii));
        end
    end

    function setText(h, txt)
        if isvalid(fig), h.Text = txt; end
    end

    function addRow(r)
        if ~isvalid(fig), return; end
        tbl.Data = [{r.t, r.state, r.action, strtrim([r.detail ' ' r.clips]), r.lat}; tbl.Data];
    end

    function updateUELabel()
        if ~isvalid(fig), return; end
        [lblUE.Text, lblUE.FontColor] = eng.linkStatus();
    end

    function addNote(src)
        if ~isempty(src.Value)
            eng.note(src.Value);
            src.Value = '';
        end
    end

    function onKey(~,evt)
        if isequal(fig.CurrentObject, edtNote), return; end
        eng.handleKey(evt.Key);
    end

    function onClose(~,~)
        eng.close();
        delete(fig);
    end
end

% ---------------- helpers ----------------
function s = dash(x), if isempty(x), s = '-'; else, s = x; end, end
