// The C ABI of the bridge, for Swift. engine/apxrun/include is on the header
// search path of the app target. The header is plain C declarations, so it is
// included in simulator builds too, where no engine library is linked.
#pragma once
#include "apxrun.h"
#include "omni.h"
