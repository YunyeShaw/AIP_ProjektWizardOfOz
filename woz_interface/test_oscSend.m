%% Use oscsend.m


u = udp('127.0.0.1', 9001);
fopen(u);
oscsend(u, '/play', 'sssiii', 'Taro','face','Face', 0,0,1);
fclose(u);
delete(u);