classdef WozEngine < handle
%WOZENGINE Dialogue state machine, clip playback, UE5 link and logging (no UI).
%
%   Shared by WoZControl.m (programmatic GUI) and WizardOfOzGUI.mlapp.
%   The UI only calls the public methods below and reacts to the callbacks:
%
%     eng = WozEngine(WozEngine.defaultConfig('ParticipantID','P01'));
%     eng.OnState  = @(e) ...   % state / slots / intents changed -> rebuild buttons
%     eng.OnSaying = @(txt) ... % text of the clip the waiter is saying now
%     eng.OnLog    = @(row) ... % row: struct t,state,action,detail,clips,lat (strings)
%     eng.OnLink   = @(e) ...   % UE5 link status changed -> see linkStatus()
%     eng.begin();              % logs session start, connects to UE5 if UE5Port>0
%
%   Actions: choose(k) undo() restart() fallback() replay() stop() gesture(name)
%            note(text) handleKey(key) connect() close()
%
%   TCP protocol to UE5 (one JSON object per line) is documented in README.md.

    properties (SetAccess = private)
        T                    % dialogue tree (dialogueTree.m)
        G                    % gesture list
        cfg                  % options struct (see defaultConfig)
        state  = ''          % current dialogue state name
        dish   = ''
        drink  = ''
        lastClips = {}
        logFile = ''
        ueOK   = false       % true once UE5 has answered
    end

    properties (Access = public)
        OnState  = @(~) []
        OnSaying = @(~) []
        OnLog    = @(~) []
        OnLink   = @(~) []
    end

    properties (Access = private)
        history = {}
        player  = []
        queue   = {}
        t0
        conn    = []
        tts     = []
        seq     = 0
        pending
        waitTimer = []
        closed  = false
        localAudio
        ueDriven
    end

    methods (Static)
        function cfg = defaultConfig(varargin)
            %DEFAULTCONFIG Parse name/value options (same options as WoZControl).
            p = inputParser;
            here = fileparts(mfilename('fullpath'));
            p.addParameter('AudioDir',   fullfile(here,'audio'));
            p.addParameter('LogDir',     fullfile(here,'logs'));
            p.addParameter('UE5Host',    '127.0.0.1');
            p.addParameter('UE5Port',    0);
            p.addParameter('AudioOutput','');
            p.addParameter('DoneTimeout', 2.0);
            p.addParameter('UseTTS',     true);
            p.addParameter('ParticipantID', '');
            p.parse(varargin{:});
            cfg = p.Results;
            if isempty(cfg.AudioOutput)
                if cfg.UE5Port > 0, cfg.AudioOutput = 'ue5'; else, cfg.AudioOutput = 'matlab'; end
            end
            cfg.AudioOutput = validatestring(cfg.AudioOutput, {'matlab','ue5','both'});
        end

        function G = gestureList()
            % name = what UE5 receives; key = keyboard shortcut. Edit freely.
            G = struct('name',{'nod','shake_head','smile','listen','think','point_menu','wave','idle'}, ...
                       'label',{'Nod','Shake head','Smile','Listen','Think','Point at menu','Wave','Back to idle'}, ...
                       'key',{'q','w','e','a','d','z','x','c'});
        end
    end

    methods
        function obj = WozEngine(cfg)
            if nargin < 1, cfg = WozEngine.defaultConfig(); end
            if isempty(cfg.ParticipantID), cfg.ParticipantID = 'P00'; end
            obj.cfg = cfg;
            obj.localAudio = any(strcmp(cfg.AudioOutput, {'matlab','both'}));
            obj.ueDriven   = any(strcmp(cfg.AudioOutput, {'ue5','both'})) && cfg.UE5Port > 0;
            obj.T = dialogueTree();
            obj.G = WozEngine.gestureList();
            obj.state = obj.T.start;
            obj.t0 = tic;
            obj.pending = struct('seq',{},'clip',{},'tSent',{});   % play commands awaiting "done"

            if ~exist(cfg.LogDir,'dir'), mkdir(cfg.LogDir); end
            stamp = char(datetime('now','Format','yyyyMMdd_HHmmss'));
            obj.logFile = fullfile(cfg.LogDir, sprintf('%s_%s.csv', cfg.ParticipantID, stamp));
            fid = fopen(obj.logFile,'w');
            fprintf(fid,'wallclock,t_sec,state,action,detail,clips,seq,latency_ms\n'); fclose(fid);

            if obj.localAudio && cfg.UseTTS && ispc
                try
                    NET.addAssembly('System.Speech');
                    obj.tts = System.Speech.Synthesis.SpeechSynthesizer;
                catch
                    obj.tts = [];
                end
            end
        end

        function begin(obj)
            %BEGIN Call once after the On* callbacks are set.
            obj.logEvent('session','start',sprintf('audio=%s ue5=%s:%d', ...
                obj.cfg.AudioOutput,obj.cfg.UE5Host,obj.cfg.UE5Port),{});
            obj.OnState(obj);
            if obj.cfg.UE5Port > 0, obj.connect(); else, obj.OnLink(obj); end
        end

        function close(obj)
            if obj.closed, return; end
            obj.stopAudio(false);
            obj.logEvent(obj.state,'session','end',{});
            if ~isempty(obj.conn), try, configureCallback(obj.conn,'off'); catch, end, end %#ok<*NOCOMMA>
            obj.conn = [];
            obj.closed = true;
        end

        function delete(obj)
            try, obj.close(); catch, end
        end

        % ---------- read-only helpers for the UI ----------
        function s = title(obj),   s = obj.T.states.(obj.state).title; end
        function I = intents(obj), I = obj.T.states.(obj.state).intents; end

        function [txt, rgb] = linkStatus(obj)
            c = obj.cfg;
            if c.UE5Port <= 0
                txt = 'UE5: off (local audio)'; rgb = [.4 .4 .4];
            elseif isempty(obj.conn)
                txt = sprintf('UE5: not connected  %s:%d',c.UE5Host,c.UE5Port); rgb = [.8 0 0];
            elseif obj.ueOK
                txt = sprintf('UE5: connected  %s:%d  (audio: %s)',c.UE5Host,c.UE5Port,c.AudioOutput);
                rgb = [0 .55 0];
            else
                txt = sprintf('UE5: no reply  %s:%d  (audio: %s)',c.UE5Host,c.UE5Port,c.AudioOutput);
                rgb = [.85 .45 0];
            end
        end

        % ---------- dialogue actions ----------
        function choose(obj, k)
            S = obj.T.states.(obj.state);
            if k > numel(S.intents) || k < 1, return; end
            it = S.intents(k);
            obj.history{end+1} = struct('state',obj.state,'dish',obj.dish,'drink',obj.drink);
            prev = obj.state;
            for s = 1:2:numel(it.set)
                obj.(it.set{s}) = it.set{s+1};
            end
            clips = obj.resolveClips(it.play);
            obj.state = it.next;
            obj.logEvent(prev,'intent',it.label,clips);
            obj.playClips(clips,'play');
            obj.OnState(obj);
        end

        function fallback(obj)
            obj.logEvent(obj.state,'fallback','unsupported reply',{obj.T.fallbackClip});
            obj.playClips({obj.T.fallbackClip},'play');
        end

        function undo(obj)
            if isempty(obj.history), return; end
            h = obj.history{end}; obj.history(end) = [];
            obj.stopAudio(false);
            obj.state = h.state; obj.dish = h.dish; obj.drink = h.drink;
            obj.logEvent(obj.state,'undo','',{});
            obj.OnState(obj);
        end

        function restart(obj)
            obj.state = obj.T.start; obj.dish = ''; obj.drink = ''; obj.history = {};
            obj.logEvent(obj.state,'start_dialogue','',obj.T.startClips);
            obj.playClips(obj.T.startClips,'play');
            obj.OnState(obj);
        end

        function replay(obj)
            obj.playClips(obj.lastClips,'replay');
        end

        function stop(obj)
            obj.stopAudio(true);
        end

        function gesture(obj, name)
            sq = obj.sendUE5(struct('event','gesture','name',name));
            obj.logEvent(obj.state,'gesture',name,{},sq);
        end

        function note(obj, text)
            if ~isempty(text), obj.logEvent(obj.state,'note',text,{}); end
        end

        function handled = handleKey(obj, k)
            %HANDLEKEY Keyboard shortcuts: 1-9 intents, gesture keys, f r s backspace.
            handled = true;
            if isscalar(k) && k>='1' && k<='9'
                obj.choose(str2double(k));
            elseif strncmp(k,'numpad',6)
                obj.choose(str2double(k(end)));
            else
                gi = find(strcmp({obj.G.key},k),1);
                if ~isempty(gi), obj.gesture(obj.G(gi).name); return; end
                switch k
                    case 'f',         obj.fallback();
                    case 'r',         obj.replay();
                    case 's',         obj.stop();
                    case 'backspace', obj.undo();
                    otherwise,        handled = false;
                end
            end
        end

        % ---------- UE5 link ----------
        function connect(obj)
            if obj.cfg.UE5Port <= 0, return; end
            if ~isempty(obj.conn), try, configureCallback(obj.conn,'off'); catch, end, end
            obj.conn = []; obj.ueOK = false;
            try
                c = tcpclient(obj.cfg.UE5Host, obj.cfg.UE5Port, 'ConnectTimeout', 3);
                configureTerminator(c, 'LF');
                configureCallback(c, 'terminator', @(src,~) obj.onTcp(src));
                obj.conn = c;
                obj.logEvent(obj.state,'ue5_connect','ok',{});
                obj.doPing();
            catch err
                obj.logEvent(obj.state,'ue5_connect',['failed: ' err.message],{});
            end
            obj.OnLink(obj);
        end
    end

    methods (Access = private)
        function doPing(obj)
            sq = obj.sendUE5(struct('event','ping'));
            obj.pending(end+1) = struct('seq',sq,'clip','__ping__','tSent',toc(obj.t0));
        end

        function clips = resolveClips(obj, play)
            clips = play;
            for q = 1:numel(clips)
                if strcmp(clips{q},'$CONFIRM')
                    d = obj.dish; if isempty(d), d = 'pasta'; end
                    dr = obj.drink; if isempty(dr), dr = 'none'; end
                    clips{q} = sprintf('C_%s_%s', d, dr);
                end
            end
        end

        % ---------- clip playback / sequencing ----------
        function playClips(obj, clips, why)
            if isempty(clips), return; end
            obj.stopAudio(false);
            obj.lastClips = clips;
            obj.queue = clips;
            if strcmp(why,'replay'), obj.logEvent(obj.state,'replay','',clips); end
            obj.playNext();
        end

        function playNext(obj)
            if isempty(obj.queue) || obj.closed, return; end
            id = obj.queue{1}; obj.queue(1) = [];
            txt = '';
            if isKey(obj.T.clips,id), txt = obj.T.clips(id); end
            obj.OnSaying(sprintf('[%s]  %s', id, txt));

            dur = obj.clipDuration(id, txt);
            ueActive = obj.ueDriven && ~isempty(obj.conn);
            if ueActive
                sq = obj.sendUE5(struct('event','play','clip',id,'state',obj.state, ...
                    'dish',obj.dish,'drink',obj.drink,'text',txt,'duration',dur));
                obj.pending(end+1) = struct('seq',sq,'clip',id,'tSent',toc(obj.t0));
                obj.logEvent(obj.state,'ue5_play',id,{},sq);
                obj.armTimeout(sq, id, dur + obj.cfg.DoneTimeout);   % UE5 "done" advances the queue
            end
            if obj.localAudio
                obj.playLocal(id, txt, ~ueActive);          % local audio advances only if UE5 doesn't
            elseif ~ueActive
                obj.playNext();
            end
        end

        function playLocal(obj, id, txt, chain)
            f = fullfile(obj.cfg.AudioDir,[id '.wav']);
            if isfile(f)
                [y,fs] = audioread(f);
                obj.player = audioplayer(y,fs);
                play(obj.player);
                % advance with a timer instead of StopFcn: on macOS StopFcn can fire
                % right after play(), which made the next clip start immediately
                if chain, obj.armLocalTimer(size(y,1)/fs + 0.15); end
            elseif obj.cfg.UseTTS && ismac
                system('killall say 2>/dev/null');
                system(['say "' strrep(txt,'"','') '" &']);
                if chain, obj.armLocalTimer(obj.clipDuration(id,txt)); end
            elseif ~isempty(obj.tts)
                obj.tts.SpeakAsyncCancelAll();
                obj.tts.SpeakAsync(txt);
                if chain, obj.armLocalTimer(obj.clipDuration(id,txt)); end
            else
                fprintf('[WoZ] missing audio %s : %s\n', f, txt);
                if chain, obj.playNext(); end
            end
        end

        function onLocalDone(obj)
            if ~isempty(obj.queue), obj.playNext(); end
        end

        function d = clipDuration(obj, id, txt)
            f = fullfile(obj.cfg.AudioDir,[id '.wav']);
            if isfile(f)
                info = audioinfo(f); d = info.Duration;
            else
                d = 0.5 + 0.07*numel(txt);       % rough speech-length estimate
            end
        end

        function armTimeout(obj, sq, id, secs)
            obj.clearTimer();
            obj.waitTimer = timer('StartDelay',round(secs,3),'TimerFcn',@(~,~) obj.onTimeout(sq,id));
            start(obj.waitTimer);
        end

        function armLocalTimer(obj, secs)
            obj.clearTimer();
            obj.waitTimer = timer('StartDelay',round(secs,3),'TimerFcn',@(~,~) obj.onLocalDone());
            start(obj.waitTimer);
        end

        function clearTimer(obj)
            if ~isempty(obj.waitTimer) && isvalid(obj.waitTimer)
                stop(obj.waitTimer); delete(obj.waitTimer);
            end
            obj.waitTimer = [];
        end

        function onTimeout(obj, sq, id)
            if obj.closed, return; end
            idx = find([obj.pending.seq]==sq, 1);
            if isempty(idx), return; end                 % done already arrived
            obj.pending(idx) = [];
            obj.logEvent(obj.state,'ue5_timeout',id,{},sq);
            obj.ueOK = false; obj.OnLink(obj);
            obj.playNext();
        end

        function stopAudio(obj, logIt)
            obj.queue = {};
            obj.clearTimer();
            if ~isempty(obj.player) && isvalid(obj.player) && isplaying(obj.player)
                obj.player.StopFcn = '';
                stop(obj.player);
            end
            if ~isempty(obj.tts), obj.tts.SpeakAsyncCancelAll(); end
            if ismac && obj.localAudio, system('killall say 2>/dev/null'); end
            if ~isempty(obj.pending)
                obj.pending = obj.pending(strcmp({obj.pending.clip},'__ping__'));
                obj.sendUE5(struct('event','stop'));
            end
            if logIt, obj.logEvent(obj.state,'stop','',{}); end
        end

        % ---------- TCP link to UE5 ----------
        function sq = sendUE5(obj, msg)
            sq = NaN;
            if isempty(obj.conn), return; end
            obj.seq = obj.seq + 1; sq = obj.seq;
            msg.seq = sq;
            msg.t = round(toc(obj.t0),4);
            try
                writeline(obj.conn, jsonencode(msg));
            catch err
                obj.logEvent(obj.state,'ue5_send_failed',err.message,{});
                obj.conn = []; obj.ueOK = false; obj.OnLink(obj);
            end
        end

        function onTcp(obj, src)
            if obj.closed, return; end
            while src.NumBytesAvailable > 0
                line = strtrim(char(readline(src)));
                if isempty(line), continue; end
                try
                    m = jsondecode(line);
                catch
                    obj.logEvent(obj.state,'ue5_bad_msg',line,{}); continue
                end
                if ~isfield(m,'event'), continue; end
                sq = NaN; if isfield(m,'seq'), sq = m.seq; end
                clip = ''; if isfield(m,'clip'), clip = m.clip; end
                idx = find([obj.pending.seq]==sq, 1);
                lat = NaN;
                if ~isempty(idx), lat = 1000*(toc(obj.t0) - obj.pending(idx).tSent); end
                obj.ueOK = true; obj.OnLink(obj);
                switch m.event
                    case 'started'
                        obj.logEvent(obj.state,'ue5_started',clip,{},sq,lat);
                    case 'done'
                        obj.logEvent(obj.state,'ue5_done',clip,{},sq,lat);
                        if ~isempty(idx)
                            obj.pending(idx) = [];
                            obj.clearTimer();
                            obj.playNext();
                        end
                    case 'pong'
                        obj.logEvent(obj.state,'ue5_pong','',{},sq,lat);
                        if ~isempty(idx), obj.pending(idx) = []; end
                    otherwise
                        obj.logEvent(obj.state,['ue5_' m.event],clip,{},sq,lat);
                end
            end
        end

        % ---------- logging ----------
        function logEvent(obj, state, action, detail, clips, sq, lat)
            if nargin < 6, sq = NaN; end
            if nargin < 7, lat = NaN; end
            t = toc(obj.t0);
            wc = char(datetime('now','Format','yyyy-MM-dd HH:mm:ss.SSS'));
            cl = strjoin(clips,'+');
            fid = fopen(obj.logFile,'a');
            fprintf(fid,'%s,%.3f,%s,%s,"%s",%s,%s,%s\n', wc, t, state, action, ...
                strrep(detail,'"',''''), cl, WozEngine.numStr(sq), WozEngine.numStr(lat,'%.1f'));
            fclose(fid);
            obj.OnLog(struct('t',sprintf('%.2f',t),'state',state,'action',action, ...
                'detail',detail,'clips',cl,'lat',WozEngine.numStr(lat,'%.0f')));
        end
    end

    methods (Static, Access = private)
        function s = numStr(x, fmt)
            if nargin < 2, fmt = '%d'; end
            if isempty(x) || isnan(x), s = ''; else, s = sprintf(fmt, x); end
        end
    end
end
