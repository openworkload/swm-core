CC=g++
SWM_C_LIB=../lib
CFLAGS=-I${_KERL_ACTIVE_DIR}/usr/include\
       -I${SWM_C_LIB}\
       -Werror\
       -pedantic\
       -Wall\
       -Wextra\
       -Wformat\
       -Wformat-security\
       -O2\
       -g\
       -fstack-protector-strong\
       -U_FORTIFY_SOURCE\
       -D_FORTIFY_SOURCE=2\
       -fPIE\
       -std=c++17\
       -Wno-deprecated-declarations\
       -MMD\
       -MP
LDFLAGS=-L${_KERL_ACTIVE_DIR}/usr/lib\
        -pie\
        -Wl,-z,relro\
        -Wl,-z,now
LIBS=-lei\
     -lpthread\
     -ldl

SRCS=$(shell echo *.cpp)
SRCS_LIB=$(shell echo $(SWM_C_LIB)/*.cpp)
OBJS=$(SRCS:.cpp=.o) $(SRCS_LIB:.cpp=.o)
DEPS=$(OBJS:.o=.d)
TARGET=swm-porter

CHECK=cppcheck
CHECK_ARGS=--enable=all\
           --language=cpp\
           --std=cpp14\
           --suppress=missingIncludeSystem\
           -I${SWM_C_LIB}

# Build lib objects first so header-driven rebuilds stay consistent.
.PHONY: lib
all: $(TARGET)

lib:
	$(MAKE) -C $(SWM_C_LIB)

%.o: %.cpp
	$(CC) -fPIC -c -o $@ $< $(CFLAGS)

$(TARGET): lib $(OBJS)
	$(CC) -o $@ $(OBJS) $(LDFLAGS) $(LIBS)
	objcopy --only-keep-debug $@ $@.debug
	strip --strip-debug $@
	objcopy --add-gnu-debuglink=$@.debug $@

clean:
	rm -f ./*.o ./*.d $(TARGET) $(TARGET).debug

-include $(DEPS)

check:
	$(CHECK) $(CHECK_ARGS) .

