FROM --platform=linux/amd64 alpine:3.23.8
RUN apk add -q linux-virt busybox-static cpio
COPY init /r/init
RUN mkdir -p /r/bin /r/proc /r/sys /r/dev /r/lib/modules && chmod 755 /r/init && cp /bin/busybox.static /r/bin/busybox && ln -s busybox /r/bin/sh && cp -r /lib/modules/* /r/lib/modules/ && cd /r && find . | cpio -o -H newc 2>/dev/null | gzip -1 > /boot/i.gz
CMD ["tar","-C","/boot","-chf","-","vmlinuz-virt","i.gz"]
